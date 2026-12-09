# frozen_string_literal: true

# Reproduces on the real adapter the traces TLC finds for TxKept
# (tx_lost_on_retry.cfg), Materializes (restore_begin_dropped.cfg),
# NoInternalError (restart_restore.cfg) and DeadlineRespected
# (deadline_per_budget.cfg). Copy into activerecord/test/cases/ of a
# rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/restore_after_retry_test.rb
#
# The assertions describe what happens today (rails/rails 1afd4d07a81), so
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

  # reset_transaction(restore: true) sets the transactions aside and puts them
  # back after its block. When the block raises it does not, so the retry in
  # reconnect! sets an empty TransactionManager aside and restores that.
  test "a reconnect whose configure_connection fails once forgets the open transaction" do
    fail_configure_once

    @connection.transaction do
      @connection.reconnect!(restore_transactions: true) # as verify! does after a failed query

      assert_not_predicate @connection, :transaction_open?
      @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)")
      raise ActiveRecord::Rollback
    end

    assert_equal 1, rows, "the insert was rolled back"
  end

  # The same since #59567 when a query of configure_connection is dropped: it
  # no longer reconnects by itself, so it reaches the retry of reconnect!.
  test "a reconnect whose configure query is dropped once forgets the open transaction" do
    fail_configure_once(through_query: true)

    @connection.begin_transaction
    @connection.reconnect!(restore_transactions: true)

    assert_not_predicate @connection, :transaction_open?
  end

  # restore! clears @materialized and sends BEGIN again. When that BEGIN is
  # dropped, the retry of reconnect! finds a transaction that is not
  # materialized and skips it, and nothing sends its BEGIN later. Before
  # #59567 the BEGIN reconnected by itself and was sent again.
  test "a reconnect whose restoring BEGIN is dropped once leaves a transaction the server does not have" do
    drop_next_begin = false
    @connection.define_singleton_method(:begin_db_transaction) do
      with_raw_connection(allow_retry: true, materialize_transactions: false) do
        if drop_next_begin
          drop_next_begin = false
          raise ActiveRecord::ConnectionFailed, "connection dropped"
        end
      end
      super()
    end

    @connection.transaction do
      @connection.materialize_transactions
      drop_next_begin = true
      @connection.reconnect!(restore_transactions: true)

      assert_predicate @connection, :transaction_open?
      assert_not_predicate @connection.current_transaction, :materialized?
      @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)")
      raise ActiveRecord::Rollback
    end

    assert_equal 1, rows, "the insert was rolled back"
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

  private
    def rows
      @connection.reconnect!
      @connection.select_value("SELECT COUNT(*) FROM #{TABLE}")
    end

    def fail_configure_once(through_query: false)
      failed = false
      fail_once = -> do
        unless failed
          failed = true
          raise ActiveRecord::ConnectionFailed, "connection dropped"
        end
      end
      @connection.define_singleton_method(:configure_connection) do
        if through_query
          with_raw_connection(allow_retry: true, materialize_transactions: false) { fail_once.call }
        else
          fail_once.call
        end
        super()
      end
    end
end
