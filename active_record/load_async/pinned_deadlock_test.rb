# frozen_string_literal: true

# The deadlock of a scheduled query read inside a transaction block of a
# transactional test, and its fix, rails/rails#60650 (design 3 of this model).
# Copy into activerecord/test/cases/ of a rails/rails checkout, with
# load_async_helper.rb, and run:
#
#   cd activerecord && bin/test test/cases/pinned_deadlock_test.rb
#
# The first test asserts the fix: it passes on 5f68f62bd6e, the merge, and
# fails on 93391b1b344, its first parent. It is the trace of
# before_60650.cfg. The second is a control, which passes on both.
#
# In a transactional test every thread gets the pinned connection, whose @lock
# is a monitor. Before #60650 the executor took the intent's mutex, then that
# monitor, in execute_intent. A reader inside a transaction block holds the
# monitor to the end of the block (TransactionManager#within_new_transaction),
# and takes the mutex to read the result: neither could go on. The executor
# now takes the connection's lock before the mutex.
require_relative "load_async_helper"
require "timeout"

class PinnedDeadlockTest < ActiveRecord::TestCase
  include LoadAsyncHelper
  self.use_transactional_tests = true

  test "#60650: a scheduled query read inside a transaction block returns" do
    main = @main
    at_query = Concurrent::Event.new
    in_transaction = Concurrent::Event.new
    wrap(:start_intent_log) do |original, intent|
      if Thread.current != main && intent.processed_sql.include?("pinned_deadlock")
        at_query.set # before #60650 the executor holds the mutex here, not the lock
        in_transaction.wait(1)
      end
      original.call(intent)
    end

    assert_kind_of ActiveSupport::Concurrency::ThreadMonitor, @connection.lock
    future = @connection.select_all("SELECT 1 AS pinned_deadlock", async: true)
    assert at_query.wait(5), "the executor did not get to the query"

    rows = nil
    ActiveRecord::Base.transaction(requires_new: true) do
      in_transaction.set
      rows = Timeout.timeout(3) { future.result.rows }
    end

    assert_equal [[1]], rows
  end

  # The new order of the locks leaves a checkout and a query of another thread
  # of the test as they were.
  test "another thread of the test checks the connection out and queries while the executor runs" do
    main = @main
    sending = Concurrent::Event.new
    other = nil
    other_waited = false
    wrap(:perform_query, :private) do |original, raw_connection, intent|
      if Thread.current != main && intent.processed_sql.include?("pinned_deadlock")
        sending.set # the executor holds the connection's lock, and the mutex
        # until the other thread waits for that lock, in its checkout
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
        sleep 0.001 until (other_waited = other&.status == "sleep") || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      end
      original.call(raw_connection, intent)
    end

    future = @connection.select_all("SELECT 2 AS pinned_deadlock", async: true)
    assert sending.wait(5), "the executor did not get to the query"
    other = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { |c| c.select_value("SELECT 7") }
    end

    assert_equal [[2]], Timeout.timeout(5) { future.result.rows }
    assert other_waited, "the other thread waited for the connection's lock while the executor ran"
    assert_equal 7, Timeout.timeout(5) { other.value }
  end
end
