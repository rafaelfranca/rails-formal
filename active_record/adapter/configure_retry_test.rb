# frozen_string_literal: true

# Replays on the real adapter the trace TLC finds for TxKept
# (before_60301.cfg). Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/configure_retry_test.rb
#
# The assertions describe the fixed behaviour. The lost transaction was fixed
# by https://github.com/rails/rails/pull/60301: the tests fail on its parent
# commit (0da8c48938a3, the first parent of its merge 0eafe73d86fe).
require "cases/helper"

class ConfigureRetryTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLE = "configure_retry"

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

  # reset_transaction(restore: true) sets the transactions aside and yields to
  # configure_connection. Before the fix, when that raised, the empty
  # TransactionManager stayed, the retry in reconnect! set it aside and
  # restored it, and the writes of the block were committed at once.
  test "a reconnect whose configure_connection fails once keeps the open transaction" do
    fail_configure_once
    assert_rollback_after_reconnect_leaves_no_row
  end

  # The same when a query of configure_connection is dropped: since #59567 it
  # no longer reconnects by itself, so it reaches the retry of reconnect!.
  test "a reconnect whose configure query is dropped once keeps the open transaction" do
    fail_configure_once(through_query: true)
    assert_rollback_after_reconnect_leaves_no_row
  end

  private
    def assert_rollback_after_reconnect_leaves_no_row
      @connection.transaction do
        @connection.materialize_transactions
        @connection.reconnect!(restore_transactions: true) # as verify! does after a failed query

        assert_predicate @connection, :transaction_open?
        assert_predicate @connection.current_transaction, :materialized?
        @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)")
        raise ActiveRecord::Rollback
      end

      assert_equal 0, rows, "the insert was committed"
    end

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
