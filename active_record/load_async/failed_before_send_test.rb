# frozen_string_literal: true

# A scheduled query whose connection is not ready, or whose attempt raises
# before it is sent, and its fix, rails/rails#60652 (design 1 of this
# directory). Copy into activerecord/test/cases/ of a rails/rails checkout,
# with load_async_helper.rb, and run:
#
#   cd activerecord && bin/test test/cases/failed_before_send_test.rb
#
# The tests assert the fix: they pass on 2aec7ea9288, the merge, and fail on
# 710e3a4dec2, its first parent.
#
# Before #60652 execute_intent's rescue called finish_log, which finalized the
# intent, and nothing made its result available: pending? stayed true.
# Whoever ran the intent next sent the query, and deliver_result raised
# FinalizedError. Both rescues of run_query! now set @raw_result_available, so
# nobody runs the intent again and the reader gets the error of the attempt.
#
# The first test needs no interleaving: the executor fails, then the reader
# reads (executor_fails_first.cfg). The second is the trace of
# before_60652_reader_fails_first.cfg: the reader's fallback fails, and the
# executor gets to the intent before the reader settles the failure in
# pump_retries. The third is that of before_60652_reader_raises_early.cfg.
require_relative "load_async_helper"

class FailedBeforeSendTest < ActiveRecord::TestCase
  include LoadAsyncHelper
  self.use_transactional_tests = false

  test "#60652: the executor's connection is not ready, and the reader gets its error" do
    main = @main
    wrap(:ensure_connection_ready, :private) do |original, **options|
      raise ActiveRecord::ConnectionFailed, "server is down" unless Thread.current == main
      original.call(**options)
    end
    sent = record_queries("failed_before_send")

    future = @connection.select_all("SELECT 1 AS failed_before_send", async: true)
    wait_for_executor

    assert_not_predicate future, :pending?
    error = assert_raises(ActiveRecord::ActiveRecordError) { future.result }
    assert_instance_of ActiveRecord::ConnectionFailed, error, "not FinalizedError"
    assert_empty sent, "nobody sends the query after the failure"
  end

  test "#60652: the reader's fallback fails, and an executor that comes next skips the query" do
    main = @main
    wrap(:ensure_connection_ready, :private) do |original, **options|
      raise ActiveRecord::ConnectionFailed, "server is down" if Thread.current == main && Thread.current[:fail_ready]
      original.call(**options)
    end
    sent = record_queries("failed_before_send")

    future, intent = schedule_held_back("SELECT 2 AS failed_before_send")
    # the reader has no lease, as in the configuration: its fallback checks a
    # connection out, and checks it in before the rescue of execute_or_wait
    pool = @connection.pool
    pool.release_connection
    assert_not pool.active_connection?
    # The executor gets to the intent after the reader left the intent's mutex
    # and before its pump_retries.
    intent.define_singleton_method(:pump_retries) do
      if Thread.current == main && finalized?
        singleton_class.send(:remove_method, :pump_retries)
        Thread.new { execute_or_skip }.join
      end
      super()
    end

    Thread.current[:fail_ready] = true
    error = assert_raises(ActiveRecord::ActiveRecordError) { future.result }

    assert_instance_of ActiveRecord::ConnectionFailed, error, "the reader gets its own error, not FinalizedError"
    assert_empty sent, "the executor skipped the query"
    assert_nil intent.log_handle, "and started no log"
  ensure
    Thread.current[:fail_ready] = nil
  end

  # The fallback raises before the begin of execute_intent, so nothing
  # finalizes the intent. Before #60652 it stayed pending, the executor ran it
  # while the reader was in ensure_result, and the reader cast the result on the
  # executor's connection.
  test "#60652: the reader's fallback raises before it sends, and the reader gets that error" do
    main = @main
    wrap(:materialize_transactions) do |original|
      raise ActiveRecord::StatementInvalid, "raised before the query" if Thread.current == main && Thread.current[:fail_early]
      original.call
    end
    sent = record_queries("failed_before_send")

    future, intent = schedule_held_back("SELECT 3 AS failed_before_send")
    # the reader is past the mutex, with its own error, when the executor runs
    intent.define_singleton_method(:pump_retries) do
      if Thread.current == main && error
        singleton_class.send(:remove_method, :pump_retries)
        Thread.new { execute_or_skip }.join(5)
      end
      super()
    end

    Thread.current[:fail_early] = true
    error = assert_raises(ActiveRecord::StatementInvalid) { future.result }

    assert_equal "raised before the query", error.message
    assert_empty sent, "the executor skipped the query"
  ensure
    Thread.current[:fail_early] = nil
  end
end
