# frozen_string_literal: true

# Reproduces on the real adapter the traces TLC finds for NoInternalError
# (restart_restore.cfg) and DeadlineRespected (deadline_per_budget.cfg). Copy
# into activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/restore_after_retry_test.rb
#
# The assertions describe what happens today (rails/rails 0eafe73d86fe), so
# the tests pass while the hazards exist.
require "cases/helper"

class RestoreAfterRetryTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLE = "restore_after_retry"

  setup do
    @connection = ActiveRecord::Base.connection_pool.send(:new_connection)
    @connection.define_singleton_method(:backoff) { |_| }
    @connection.connect!
    @connection.create_table(TABLE, force: true) { |t| t.integer :n }
  end

  teardown do
    @connection.reconnect!
    @connection.drop_table(TABLE, if_exists: true)
    @connection.disconnect!
  end

  # A nested transaction that restarts its parent has no BEGIN of its own, but
  # says it is materialized when its parent is. restore! then finishes an
  # instrumenter that never started.
  test "a reconnect inside a nested transaction raises an instrumentation error and disconnects" do
    @connection.begin_transaction
    @connection.begin_transaction
    assert_kind_of ActiveRecord::ConnectionAdapters::RestartParentTransaction, @connection.current_transaction
    @connection.materialize_transactions

    assert_raises(ActiveRecord::ConnectionAdapters::TransactionInstrumenter::InstrumentationNotStartedError) do
      @connection.reconnect!(restore_transactions: true)
    end
    assert_not_predicate @connection, :connected?
    assert_not_predicate @connection, :transaction_open?
  end

  # retry_deadline is checked when a query fails, against the budget of that
  # query. The reconnect that follows has a budget and a deadline of its own,
  # so a query and a connect that each fail within the deadline add up.
  test "a query is sent again later than retry_deadline after it was first sent" do
    deadline = 0.5
    @connection.define_singleton_method(:retry_deadline) { deadline }

    connects = 0
    @connection.define_singleton_method(:reconnect) do
      connects += 1
      if connects == 1
        sleep deadline * 0.6
        raise ActiveRecord::ConnectionFailed, "connection refused"
      end
      super()
    end

    sent = []
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @connection.send(:with_raw_connection, allow_retry: true) do
      sent << Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      if sent.size == 1
        sleep deadline * 0.6
        raise ActiveRecord::ConnectionFailed, "connection dropped"
      end
    end

    assert_equal 2, sent.size
    assert_operator sent.last, :>, deadline
  end
end
