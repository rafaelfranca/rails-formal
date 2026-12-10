# frozen_string_literal: true

# Reproduces on the real adapter the traces TLC finds for SavepointKept
# (user_savepoint_lost.cfg). Copy into activerecord/test/cases/ of a
# rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/user_savepoint_test.rb
#
# The assertions describe what happens today (rails/rails 2a50fce994f9), so
# the tests pass while the hazard exists. On its parent b2cc96163e53, before
# https://github.com/rails/rails/pull/60319, both fail: create_savepoint
# dirtied the transaction.
require "cases/helper"

class UserSavepointTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLE = "user_savepoint"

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

  # create_savepoint leaves the transaction clean, so a nested block restarts
  # it in place of nesting a savepoint. Its rollback is ROLLBACK and BEGIN,
  # which takes the application's savepoint with it. No connection is lost.
  test "a nested block that rolls back takes a savepoint of the application with it" do
    @connection.transaction do
      @connection.create_savepoint("first")
      assert_not_predicate @connection.current_transaction, :dirty?

      @connection.transaction(requires_new: true) do
        assert_kind_of ActiveRecord::ConnectionAdapters::RestartParentTransaction, @connection.current_transaction
        @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)")
        raise ActiveRecord::Rollback
      end

      assert_raises(ActiveRecord::StatementInvalid) { @connection.rollback_to_savepoint("first") }
    end
  end

  # The transaction is clean, so a reconnect restores it: BEGIN, and nothing
  # for the savepoint.
  test "a restore does not bring back a savepoint of the application" do
    @connection.begin_transaction
    @connection.create_savepoint("first")

    @connection.reconnect!(restore_transactions: true) # as verify! does after a failed query

    assert_equal 1, @connection.open_transactions
    assert_raises(ActiveRecord::StatementInvalid) { @connection.rollback_to_savepoint("first") }
    @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)")
    @connection.rollback_transaction

    @connection.reconnect!
    assert_equal 0, @connection.select_value("SELECT COUNT(*) FROM #{TABLE}")
  end
end
