# frozen_string_literal: true

# Replays on the real adapter the trace TLC finds for NoInternalError
# (before_60312.cfg). Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/restart_restore_test.rb
#
# The assertions describe the fixed behaviour. The instrumentation error was
# fixed by https://github.com/rails/rails/pull/60312: the tests fail on its
# parent commit (4d8ce311c9fc, the first parent of its merge ce27b41d463f).
require "cases/helper"

class RestartRestoreTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLE = "restart_restore"

  setup do
    @connection = ActiveRecord::Base.connection_pool.send(:new_connection)
    @connection.connect!
    @connection.create_table(TABLE, force: true) { |t| t.integer :n }
  end

  teardown do
    @connection.reconnect!
    @connection.drop_table(TABLE, if_exists: true)
    @connection.disconnect!
  end

  # A nested transaction that restarts its parent has no BEGIN of its own, but
  # says it is materialized when its parent is. Before the fix its restore!
  # finished an instrumenter that never started, raised
  # InstrumentationNotStartedError, and reconnect! disconnected.
  test "a reconnect inside a nested transaction that restarts its parent restores both" do
    @connection.begin_transaction
    @connection.begin_transaction
    assert_kind_of ActiveRecord::ConnectionAdapters::RestartParentTransaction, @connection.current_transaction
    @connection.materialize_transactions

    @connection.reconnect!(restore_transactions: true)

    assert_predicate @connection, :connected?
    assert_equal 2, @connection.open_transactions
    assert_predicate @connection.current_transaction, :materialized?
  end

  test "a rollback after a reconnect inside a nested transaction that restarts its parent leaves no row" do
    @connection.transaction do
      @connection.transaction(requires_new: true) do
        assert_kind_of ActiveRecord::ConnectionAdapters::RestartParentTransaction, @connection.current_transaction
        @connection.materialize_transactions
        @connection.reconnect!(restore_transactions: true) # as verify! does after a failed query
      end
      @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)")
      raise ActiveRecord::Rollback
    end

    assert_equal 0, rows, "the insert was committed"
  end

  private
    def rows
      @connection.reconnect!
      @connection.select_value("SELECT COUNT(*) FROM #{TABLE}")
    end
end
