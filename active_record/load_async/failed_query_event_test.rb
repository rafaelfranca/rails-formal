# frozen_string_literal: true

# Reproduces the traces TLC finds with lost_event.cfg and double_event.cfg.
# Copy into activerecord/test/cases/ of a rails/rails checkout, with
# load_async_helper.rb, and run:
#
#   cd activerecord && bin/test test/cases/failed_query_event_test.rb
#
# The assertions describe what happens today, so the tests pass while the
# hazard exists.
#
# The executor leaves the log of a failed query open, and its checkin finishes
# it, in finalize_remaining_intents, after it has unlocked the intent's mutex.
# A reader that finds the failure meanwhile finishes the same log, on the
# executor's connection, under no lock. finish_log is a check of @finalized,
# then the write, then the handle read from the intent and finished:
#
# - the reader checks after the executor's write and before its handle.finish:
#   it skips the log, publishes an empty buffer and raises. The event the
#   executor then adds to the buffer is never published;
# - both check before either writes, and both read the handle before either
#   clears it: the event is added to the buffer twice.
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

  test "a reader that arrives during the executor's checkin loses the event" do
    main = @main
    in_checkin = Concurrent::Event.new
    read = Concurrent::Event.new
    wrap(:finish_intent_log) do |original, intent, exception: nil|
      if Thread.current != main && intent.processed_sql.include?("failed_query_event")
        in_checkin.set # @finalized is set, the event is not in the buffer yet
        read.wait(5)
      end
      original.call(intent, exception: exception)
    end

    future = @connection.select_all("SELECT * FROM failed_query_event_lost", async: true)
    assert in_checkin.wait(5), "the executor did not get to its checkin"

    assert_raises(ActiveRecord::StatementInvalid) { future.result }
    read.set
    wait_for_executor

    assert_equal 0, @events.size, "the subscribers never get the event of the failed query"
    assert_raises(ActiveRecord::StatementInvalid) { future.result }
    assert_equal 0, @events.size, "nor when the result is read again"
  end

  test "a reader and the executor's checkin that finish the log together publish the event twice" do
    main = @main
    checked = Concurrent::CyclicBarrier.new(2)
    handle_read = Concurrent::CyclicBarrier.new(2)
    reader_at_log = Concurrent::Event.new
    executor_done = Concurrent::Event.new

    future, intent = schedule_held_back("SELECT * FROM failed_query_event_twice")
    # settle_failure runs between finish_log's check of @finalized and its write
    intent.define_singleton_method(:settle_failure) do
      super()
      checked.wait(5) if caller_locations(1, 1).first.label.end_with?("finish_log")
    end
    # finish_intent_log reads the handle, then clears it
    intent.define_singleton_method(:log_handle) do
      handle = super()
      if caller_locations(1, 1).first.label.end_with?("finish_intent_log")
        handle_read.wait(5)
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

    assert_equal 2, @events.size, "the subscribers get the event of the one query twice"
    assert_same @events[0], @events[1]
  end
end
