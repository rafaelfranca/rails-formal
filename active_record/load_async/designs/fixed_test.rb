# frozen_string_literal: true

# What the four fix designs of this directory are for. Each test has the
# number of its design in its name: it fails on rails/rails fee38901ff7 and
# passes with that design's diff applied. Two are controls, which pass on
# both: "cancel does nothing to a query the executor is running" and "another
# thread of the test checks the connection out". Copy into
# activerecord/test/cases/ of a rails/rails checkout, with
# ../load_async_helper.rb, and run:
#
#   cd activerecord && bin/test test/cases/fixed_test.rb
#
# The tests of the parent directory assert the hazards, and so fail once a
# design is applied.
require_relative "../load_async_helper"
require "timeout"

class LoadAsyncDesignsTest < ActiveRecord::TestCase
  include LoadAsyncHelper
  self.use_transactional_tests = false

  FinalizedError = ActiveRecord::ConnectionAdapters::QueryIntent::FinalizedError

  test "design 1: the executor's connection is not ready, and the reader gets its error" do
    main = @main
    wrap(:ensure_connection_ready, :private) do |original, **options|
      raise ActiveRecord::ConnectionFailed, "server is down" unless Thread.current == main
      original.call(**options)
    end
    sent = record_queries("design_1")

    future = @connection.select_all("SELECT 1 AS design_1", async: true)
    wait_for_executor

    assert_not_predicate future, :pending?
    error = assert_raises(ActiveRecord::ActiveRecordError) { future.result }
    assert_instance_of ActiveRecord::ConnectionFailed, error
    assert_empty sent, "nobody sends the query after the failure"
  end

  test "design 1: the reader's fallback fails, and an executor that comes next skips the query" do
    main = @main
    wrap(:ensure_connection_ready, :private) do |original, **options|
      raise ActiveRecord::ConnectionFailed, "server is down" if Thread.current == main && Thread.current[:fail_ready]
      original.call(**options)
    end
    sent = record_queries("design_1")

    future, intent = schedule_held_back("SELECT 2 AS design_1")
    @connection.pool.release_connection
    # the executor gets to the intent after the reader left the mutex and
    # before its pump_retries
    intent.define_singleton_method(:pump_retries) do
      if Thread.current == main && finalized?
        singleton_class.send(:remove_method, :pump_retries)
        Thread.new { execute_or_skip }.join
      end
      super()
    end

    Thread.current[:fail_ready] = true
    error = assert_raises(ActiveRecord::ActiveRecordError) { future.result }

    assert_instance_of ActiveRecord::ConnectionFailed, error
    assert_empty sent
    assert_nil intent.log_handle
  ensure
    Thread.current[:fail_ready] = nil
  end

  test "design 1: the reader's fallback raises before it sends, and the reader gets that error" do
    main = @main
    wrap(:materialize_transactions) do |original|
      raise ActiveRecord::StatementInvalid, "raised before the query" if Thread.current == main && Thread.current[:fail_early]
      original.call
    end
    sent = record_queries("design_1")

    future, intent = schedule_held_back("SELECT 3 AS design_1")
    intent.define_singleton_method(:pump_retries) do
      if Thread.current == main && error
        singleton_class.send(:remove_method, :pump_retries)
        Thread.new { execute_or_skip }.join
      end
      super()
    end

    Thread.current[:fail_early] = true
    error = assert_raises(ActiveRecord::StatementInvalid) { future.result }

    assert_equal "raised before the query", error.message
    assert_empty sent
  ensure
    Thread.current[:fail_early] = nil
  end

  test "design 2: a cancelled query is not sent, and reading it raises Canceled" do
    sent = record_queries("design_2")
    future, intent = schedule_held_back("SELECT 1 AS design_2")

    future.cancel

    assert_not_predicate future, :pending?
    Thread.new { intent.execute_or_skip }.join # the executor's job
    assert_empty sent
    assert_raises(ActiveRecord::FutureResult::Canceled) { future.result }
    assert_raises(ActiveRecord::FutureResult::Canceled) { future.result }
  end

  test "design 2: cancel does nothing to a query the executor is running" do
    main = @main
    sending = Concurrent::Event.new
    cancelled = Concurrent::Event.new
    wrap(:perform_query, :private) do |original, raw_connection, intent|
      if Thread.current != main && intent.processed_sql.include?("design_2")
        sending.set
        cancelled.wait(5)
      end
      original.call(raw_connection, intent)
    end

    future = @connection.select_all("SELECT 3 AS design_2", async: true)
    intent = future.instance_variable_get(:@intent)
    assert sending.wait(5), "the executor did not get to the query"
    future.cancel
    # cancel did not wait for the mutex: the executor still holds it, and has
    # not sent the query
    assert_predicate intent.instance_variable_get(:@mutex), :locked?
    assert_not_predicate intent, :raw_result_available?
    cancelled.set

    assert_equal [[3]], future.result.rows
  end

  test "design 4: a reader that arrives while the executor finishes the log of a failure gets its one event" do
    main = @main
    events = Concurrent::Array.new
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
      events << event if event.payload[:sql].include?("design_4")
    end
    in_finish = Concurrent::Event.new
    wrap(:finish_intent_log) do |original, intent, exception: nil|
      if Thread.current != main && intent.processed_sql.include?("design_4")
        in_finish.set
        # until the reader waits for the mutex, or would have gone past it
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.5
        sleep 0.001 until main.status == "sleep" || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      end
      original.call(intent, exception: exception)
    end

    future = @connection.select_all("SELECT * FROM design_4_missing", async: true)
    assert in_finish.wait(5), "the executor did not finish the log"

    assert_raises(ActiveRecord::StatementInvalid) { future.result }
    wait_for_executor

    assert_equal 1, events.size
    assert_equal "ActiveRecord::StatementInvalid", events.first.payload[:exception].first
    assert_raises(ActiveRecord::StatementInvalid) { future.result }
    assert_equal 1, events.size
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end
end

class LoadAsyncPinnedDesignTest < ActiveRecord::TestCase
  include LoadAsyncHelper
  self.use_transactional_tests = true

  test "design 3: a scheduled query read inside a transaction block returns" do
    main = @main
    at_query = Concurrent::Event.new
    in_transaction = Concurrent::Event.new
    wrap(:start_intent_log) do |original, intent|
      if Thread.current != main && intent.processed_sql.include?("design_3")
        at_query.set
        in_transaction.wait(1) # on fee38901ff7 the executor holds the mutex here
      end
      original.call(intent)
    end

    future = @connection.select_all("SELECT 1 AS design_3", async: true)
    assert at_query.wait(5), "the executor did not get to the query"

    rows = nil
    ActiveRecord::Base.transaction(requires_new: true) do
      in_transaction.set
      rows = Timeout.timeout(3) { future.result.rows }
    end

    assert_equal [[1]], rows
  end

  # A control, which passes on fee38901ff7 too: the new order of the locks
  # leaves a checkout and a query of another thread of the test as they were.
  test "design 3: another thread of the test checks the connection out and queries while the executor runs" do
    main = @main
    sending = Concurrent::Event.new
    other = nil
    other_waited = false
    wrap(:perform_query, :private) do |original, raw_connection, intent|
      if Thread.current != main && intent.processed_sql.include?("design_3")
        sending.set # the executor holds the connection's lock, and the mutex
        # until the other thread waits for that lock, in its checkout
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
        sleep 0.001 until (other_waited = other&.status == "sleep") || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      end
      original.call(raw_connection, intent)
    end

    future = @connection.select_all("SELECT 2 AS design_3", async: true)
    assert sending.wait(5), "the executor did not get to the query"
    other = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { |c| c.select_value("SELECT 7") }
    end

    assert_equal [[2]], Timeout.timeout(5) { future.result.rows }
    assert other_waited, "the other thread waited for the connection's lock while the executor ran"
    assert_equal 7, Timeout.timeout(5) { other.value }
  end
end
