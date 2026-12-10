# frozen_string_literal: true

# Replays on the real adapter the traces TLC finds for SavepointKept and
# NoInternalError (before_60349.cfg, before_60349_raises.cfg). Copy into
# activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/user_savepoint_test.rb
#
# The assertions describe the fixed behaviour. The lost savepoint was fixed
# by https://github.com/rails/rails/pull/60349: create_savepoint dirties the
# transaction again. Both tests fail on the first parent of its merge
# 1bd07d80f327, 99ed86382e65, where the SAVEPOINT left the transaction clean.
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

  # create_savepoint dirties the transaction, so a nested block nests a
  # savepoint of its own. Before #60349 the transaction stayed clean, the
  # block restarted it, and its rollback (ROLLBACK and BEGIN) took the
  # application's savepoint with it.
  test "a nested block that rolls back keeps a savepoint of the application" do
    @connection.transaction do
      @connection.create_savepoint("first")

      @connection.transaction(requires_new: true) do
        @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)")
        raise ActiveRecord::Rollback
      end

      @connection.execute("INSERT INTO #{TABLE} (n) VALUES (2)")
      @connection.rollback_to_savepoint("first")
      assert_equal 0, @connection.select_value("SELECT COUNT(*) FROM #{TABLE}")
    end
  end

  # The transaction is dirty, so a query that loses the connection is not
  # retried in a restored transaction: it raises, and the application leaves
  # its block. Before #60349 the transaction was restored without the
  # savepoint, the query ran again, and rollback_to_savepoint raised
  # StatementInvalid.
  test "a retryable query that loses the connection after a savepoint of the application raises" do
    dropped = false
    @connection.singleton_class.define_method(:perform_query) do |raw_connection, intent|
      if !dropped && intent.processed_sql.start_with?("SELECT 1 AS lost")
        dropped = true
        raise ActiveRecord::ConnectionFailed.new("connection dropped")
      end
      super(raw_connection, intent)
    end

    assert_raises(ActiveRecord::ConnectionFailed) do
      @connection.transaction do
        @connection.create_savepoint("first")
        @connection.select_all("SELECT 1 AS lost", allow_retry: true)
        @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)")
        @connection.rollback_to_savepoint("first")
      end
    end

    @connection.reconnect!
    assert_equal 0, @connection.select_value("SELECT COUNT(*) FROM #{TABLE}")
  end
end
