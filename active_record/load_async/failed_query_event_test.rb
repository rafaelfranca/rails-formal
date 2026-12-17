# frozen_string_literal: true

# The event of a failed query, lost or published twice, and its fix,
# rails/rails#60652 (design 4 of this model). Copy into
# activerecord/test/cases/ of a rails/rails checkout, with
# load_async_helper.rb, and run:
#
#   cd activerecord && bin/test test/cases/failed_query_event_test.rb
#
# The second and third tests assert the fix: they pass on 2aec7ea9288, the
# merge, and fail on 710e3a4dec2, its first parent. They are the traces of
# before_60652_lost_event.cfg and before_60652_double_event.cfg. The first is a
# control, which passes on both.
#
# Before #60652 the executor left the log of a failed query open, and its
# checkin finished it, in finalize_remaining_intents, after it had unlocked the
# intent's mutex. A reader that found the failure meanwhile finished the same
# log, on the executor's connection, under no lock. finish_log is a check of
# @finalized, then the write, then the handle read from the intent and
# finished:
#
# - the reader checked after the executor's write and before its handle.finish:
#   it skipped the log, published an empty buffer and raised. The event the
#   executor then added to the buffer was never published;
# - both checked before either wrote, and both read the handle before either
#   cleared it: the event was added to the buffer twice.
#
# The executor now finishes the log of a failure before it unlocks the mutex,
# and the reader, which waits for the mutex, finds it finished.
require_relative "load_async_helper"

class FailedQueryEventTest < ActiveRecord::TestCase
  include LoadAsyncHelper
  self.use_transactional_tests = false

  setup do
    @events = Concurrent::Array.new
    @subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
      @events << event if event.payload[:sql].include?("failed_query_event")
    end
  end

  teardown do
    ActiveSupport::Notifications.unsubscribe(@subscriber)
  end

  test "a failed query read after the executor's checkin has one event" do
    future = @connection.select_all("SELECT * FROM failed_query_event_control", async: true)
    wait_for_executor

    assert_raises(ActiveRecord::StatementInvalid) { future.result }
    assert_equal 1, @events.size
  end

  test "#60652: a reader that arrives while the executor finishes the log of a failure gets its one event" do
    main = @main
    in_finish = Concurrent::Event.new
    wrap(:finish_intent_log) do |original, intent, exception: nil|
      if Thread.current != main && intent.processed_sql.include?("failed_query_event")
        in_finish.set # @finalized is set, the event is not in the buffer yet
        # until the reader waits for the mutex, or would have gone past it
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.5
        sleep 0.001 until main.status == "sleep" || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      end
      original.call(intent, exception: exception)
    end

    future = @connection.select_all("SELECT * FROM failed_query_event_lost", async: true)
    assert in_finish.wait(5), "the executor did not finish the log"

    assert_raises(ActiveRecord::StatementInvalid) { future.result }
    wait_for_executor

    assert_equal 1, @events.size, "the subscribers get the event of the failed query"
    assert_equal "ActiveRecord::StatementInvalid", @events.first.payload[:exception].first
    assert_raises(ActiveRecord::StatementInvalid) { future.result }
    assert_equal 1, @events.size, "and only once when the result is read again"
  end

  test "#60652: a reader and the executor that finish the log of a failure publish its event once" do
    main = @main
    checked = Concurrent::CyclicBarrier.new(2)
    handle_read = Concurrent::CyclicBarrier.new(2)
    reader_at_log = Concurrent::Event.new
    executor_done = Concurrent::Event.new

    future, intent = schedule_held_back("SELECT * FROM failed_query_event_twice")
    # Before #60652 the two threads met here, between finish_log's check of
    # @finalized and its write; now the executor gets here alone, with the
    # mutex, and goes on after a second.
    intent.define_singleton_method(:settle_failure) do
      super()
      checked.wait(1) if caller_locations(1, 1).first.label.end_with?("finish_log")
    end
    # finish_intent_log reads the handle, then clears it
    intent.define_singleton_method(:log_handle) do
      handle = super()
      if caller_locations(1, 1).first.label.end_with?("finish_intent_log")
        handle_read.wait(1)
        # the reader publishes what the buffer has once it has finished the
        # log: let the executor add its event first
        executor_done.wait(5) if Thread.current == main
      end
      handle
    end
    # the executor waits, in its checkin, for the reader to get to finish_log
    wrap(:finalize_remaining_intents) do |original|
      reader_at_log.wait(5) unless Thread.current == main
      original.call
    end
    wrap(:handle_warnings) do |original, *args|
      reader_at_log.set if Thread.current == main
      original.call(*args)
    end

    executor = Thread.new { intent.execute_or_skip; executor_done.set }
    wait_until("the executor did not deliver the failure") { intent.raw_result_available? && !intent.instance_variable_get(:@mutex).locked? }

    assert_raises(ActiveRecord::StatementInvalid) { future.result }
    executor.join(5)

    assert_equal 1, @events.size, "the subscribers get the event of the one query once"
  end
end
