# frozen_string_literal: true

# A scheduled query whose connection is not ready raises FinalizedError
# rather than the connection's error. Copy into activerecord/test/cases/ of a
# rails/rails checkout, with load_async_helper.rb, and run:
#
#   cd activerecord && bin/test test/cases/failed_before_send_test.rb
#
# The assertions describe what happens today, so the tests pass while the
# hazard exists.
#
# execute_intent's rescue calls finish_log, which finalizes the intent, and
# nothing makes its result available: pending? stays true. Whoever runs the
# intent next sends the query, and deliver_result raises.
#
# The first test needs no interleaving: the executor fails, then the reader
# falls back. The second is the trace of reader_fails_first.cfg: the reader's
# fallback fails, and the executor runs the intent before the reader settles
# the failure in pump_retries. The third is that of reader_raises_early.cfg.
require_relative "load_async_helper"

class FailedBeforeSendTest < ActiveRecord::TestCase
  include LoadAsyncHelper
  self.use_transactional_tests = false

  test "the executor's connection is not ready: the reader sends the query and gets FinalizedError" do
    main = @main
    wrap(:ensure_connection_ready, :private) do |original, **options|
      raise ActiveRecord::ConnectionFailed, "server is down" unless Thread.current == main
      original.call(**options)
    end
    sent = record_queries("failed_before_send")

    future = @connection.select_all("SELECT 1 AS failed_before_send", async: true)
    wait_for_executor
    intent = future.instance_variable_get(:@intent)

    assert_predicate future, :pending?, "the failed intent is still pending"
    assert_predicate intent, :finalized?, "and it is finalized"
    assert_kind_of ActiveRecord::ConnectionFailed, intent.error

    error = assert_raises(ActiveRecord::ActiveRecordError) { future.result }
    assert_instance_of ActiveRecord::ConnectionAdapters::QueryIntent::FinalizedError, error,
      "the reader gets FinalizedError, not ConnectionFailed"
    assert_equal [:reader], sent, "after it sent the query itself"
  end

  test "the reader's fallback fails, and the executor runs the intent before the reader settles it" do
    main = @main
    wrap(:ensure_connection_ready, :private) do |original, **options|
      raise ActiveRecord::ConnectionFailed, "server is down" if Thread.current == main && Thread.current[:fail_ready]
      original.call(**options)
    end
    sent = record_queries("failed_before_send")
    events = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
      events << event if event.payload[:sql].include?("failed_before_send")
    end

    future, intent = schedule_held_back("SELECT 2 AS failed_before_send")
    # the reader has no lease, as in the configuration: its fallback checks a
    # connection out, and checks it in before the rescue of execute_or_wait
    pool = @connection.pool
    pool.release_connection
    assert_not pool.active_connection?
    # The executor gets to the intent after the reader left the intent's mutex
    # and before its pump_retries, which would have settled the failure.
    intent.define_singleton_method(:pump_retries) do
      if Thread.current == main && finalized?
        singleton_class.send(:remove_method, :pump_retries)
        Thread.new { execute_or_skip }.join
      end
      super()
    end

    Thread.current[:fail_ready] = true
    error = assert_raises(ActiveRecord::ActiveRecordError) { future.result }

    assert_instance_of ActiveRecord::ConnectionAdapters::QueryIntent::FinalizedError, error,
      "the reader gets the executor's FinalizedError, not its own ConnectionFailed"
    assert_equal [:executor], sent, "the executor sent the query, whose result nobody gets"
    assert_not_nil intent.log_handle, "and the log the executor started is never finished"
    assert_equal 1, events.size, "the one event is that of the reader's failed attempt"
  ensure
    Thread.current[:fail_ready] = nil
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  # The trace of reader_raises_early.cfg. The fallback raises before the begin
  # of execute_intent, so nothing finalizes the intent, and it stays pending.
  # The executor runs it while the reader is in ensure_result, which is past
  # the mutex: the reader casts the result on the executor's connection.
  test "the reader's fallback raises before it sends, and the reader casts on the executor's connection" do
    main = @main
    wrap(:materialize_transactions) do |original|
      raise ActiveRecord::StatementInvalid, "raised before the query" if Thread.current == main && Thread.current[:fail_early]
      original.call
    end
    casts = Concurrent::Array.new
    wrap(:cast_result, :private) do |original, raw_result|
      casts << [owner, ActiveSupport::IsolatedExecutionState.context]
      original.call(raw_result)
    end
    delivered = Concurrent::Event.new
    reader_cast = Concurrent::Event.new
    executor = nil

    future, intent = schedule_held_back("SELECT 3 AS failed_before_send")
    # the executor delivers the result, and waits before cast_before_release
    intent.define_singleton_method(:cast_before_release) do
      unless Thread.current == main
        delivered.set
        reader_cast.wait(5)
      end
      super()
    end
    # the reader is past the mutex, with its own error, when the executor runs
    intent.define_singleton_method(:pump_retries) do
      if Thread.current == main && error
        singleton_class.send(:remove_method, :pump_retries)
        executor = Thread.new { execute_or_skip }
        delivered.wait(5)
      end
      super()
    end

    Thread.current[:fail_early] = true
    rows = future.result.rows
    reader_cast.set
    executor.join(5)

    assert_equal [[3]], rows, "the reader gets the rows of the executor, not the error its own attempt raised"
    assert_equal 1, casts.size
    owner, context = casts.first
    assert_same main, context, "the reader cast the result"
    assert_not_same main, owner, "on a connection the executor holds"
  ensure
    Thread.current[:fail_early] = nil
    reader_cast&.set
  end
end
