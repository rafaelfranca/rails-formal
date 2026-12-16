# frozen_string_literal: true

# Reproduces the trace TLC finds with pinned_deadlock.cfg. Copy into
# activerecord/test/cases/ of a rails/rails checkout, with
# load_async_helper.rb, and run:
#
#   cd activerecord && bin/test test/cases/pinned_deadlock_test.rb
#
# The assertions describe what happens today, so the test passes while the
# hazard exists.
#
# In a transactional test every thread gets the pinned connection, whose @lock
# is a monitor. The executor takes the intent's mutex, then that monitor, in
# execute_intent. A reader inside a transaction block holds the monitor to the
# end of the block (TransactionManager#within_new_transaction), and takes the
# mutex to read the result. Neither can go on; the test gets out with a
# Timeout, which a test suite does not have.
require_relative "load_async_helper"
require "timeout"

class PinnedDeadlockTest < ActiveRecord::TestCase
  include LoadAsyncHelper
  self.use_transactional_tests = true

  test "reading a scheduled query inside a transaction block deadlocks with the executor" do
    main = @main
    has_mutex = Concurrent::Event.new
    in_transaction = Concurrent::Event.new
    wrap(:start_intent_log) do |original, intent|
      if Thread.current != main && intent.processed_sql.include?("pinned_deadlock")
        has_mutex.set # the executor holds the intent's mutex, not yet the connection's lock
        in_transaction.wait(5)
      end
      original.call(intent)
    end

    assert_kind_of ActiveSupport::Concurrency::ThreadMonitor, @connection.lock
    future = @connection.select_all("SELECT 1 AS pinned_deadlock", async: true)
    assert_instance_of ActiveRecord::FutureResult, future
    intent = future.instance_variable_get(:@intent)
    mutex = intent.instance_variable_get(:@mutex)
    assert has_mutex.wait(5), "the executor did not get to the query"

    lock_held = mutex_held = sent = nil
    assert_raises(Timeout::Error) do
      ActiveRecord::Base.transaction(requires_new: true) do
        in_transaction.set
        Timeout.timeout(1) { future.result }
      ensure
        lock_held = @connection.lock.instance_variable_get(:@owner) == Thread.current
        mutex_held = mutex.locked? && !mutex.owned?
        sent = intent.raw_result_available?
      end
    end

    assert lock_held, "the reader held the connection's lock"
    assert mutex_held, "the executor held the intent's mutex"
    assert_not sent, "and sent nothing in a second"

    # once the block has released the lock, the executor finishes
    assert_equal [[1]], future.result.rows
  end
end
