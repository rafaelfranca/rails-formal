# frozen_string_literal: true

# Replays on the real adapter the trace TLC finds for TxKept
# (before_60319.cfg). Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/savepoint_restore_test.rb
#
# The assertions describe the fixed behaviour. The lost transactions were
# fixed by https://github.com/rails/rails/pull/60319: the tests fail on its
# parent commit (b2cc96163e53, the first parent of its merge 2a50fce994f9).
require "cases/helper"

class SavepointRestoreTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLE = "savepoint_restore"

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

  # create_savepoint sent SAVEPOINT with the defaults of query_command, so it
  # marked the current transaction dirty. During a restore that is the
  # savepoint's own transaction. When the SAVEPOINT was dropped, the retry of
  # reconnect! found a dirty transaction, restored nothing, and returned with
  # no transaction open.
  test "reconnect! restores a savepoint when its SAVEPOINT loses the connection" do
    @connection.begin_transaction(joinable: false)
    @connection.begin_transaction
    assert_kind_of ActiveRecord::ConnectionAdapters::SavepointTransaction, @connection.current_transaction
    @connection.materialize_transactions

    drop_savepoint_once
    @connection.reconnect!(restore_transactions: true) # as verify! does after a failed query

    assert_equal 2, @connection.open_transactions
    assert_predicate @connection.current_transaction, :materialized?
    @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)")
    @connection.rollback_transaction
    @connection.rollback_transaction

    assert_equal 0, rows, "the insert was committed"
  end

  # The trace TLC finds: in an application's blocks a savepoint is
  # materialized and clean only once a block nested in it rolled back, so it
  # takes three levels.
  test "a rollback after a restore whose SAVEPOINT was dropped does not commit" do
    @connection.transaction(joinable: false) do
      @connection.transaction(requires_new: true) do
        @connection.transaction(requires_new: true) do
          assert_kind_of ActiveRecord::ConnectionAdapters::RestartParentTransaction, @connection.current_transaction
          @connection.select_value("SELECT 1")
          raise ActiveRecord::Rollback
        end
        drop_savepoint_once
        @connection.reconnect!(restore_transactions: true)
        @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)")
      end
      raise ActiveRecord::Rollback
    end

    assert_equal 0, rows, "the insert was committed"
  end

  private
    def rows
      @connection.reconnect!
      @connection.select_value("SELECT COUNT(*) FROM #{TABLE}")
    end

    def drop_savepoint_once
      dropped = false
      @connection.define_singleton_method(:perform_query) do |raw_connection, intent|
        if !dropped && intent.processed_sql.start_with?("SAVEPOINT")
          dropped = true
          raise ActiveRecord::ConnectionFailed, "connection dropped"
        end
        super(raw_connection, intent)
      end
    end
end
