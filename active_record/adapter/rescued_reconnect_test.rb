# frozen_string_literal: true

# Replays on the real adapter the trace TLC finds for NoInternalError
# (before_60593.cfg). Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/rescued_reconnect_test.rb
#
# The assertions describe the fixed behaviour. Since
# https://github.com/rails/rails/pull/60562 a reconnect that fails keeps the
# transactions of the block. One that failed inside its restore leaves a
# transaction that is neither materialized nor restored (@restoring), and
# materialize_transactions sent the BEGIN of that one itself, a second time.
# https://github.com/rails/rails/pull/60593 has materialize_transactions
# reconnect first, so the restore sends it. The test passes on its merge
# bc6dccadaa84 and fails on the first parent, a027a82d39cf.
require "cases/helper"

class RescuedReconnectTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLE = "rescued_reconnect"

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

  # A query that may be retried loses the connection. The reconnect connects,
  # the BEGIN of its restore is dropped, and its retry cannot connect, so
  # reconnect! gives up and raises, with the transaction put back. The block rescues that and
  # opens a nested block, which restarts its parent and so is not
  # materialized: the next query calls materialize_transactions, whose BEGIN
  # connects, and that reconnect restores the transaction and sends BEGIN.
  # Back in materialize!, BEGIN is sent a second time: SQLite rejects it, and
  # where the server takes it, as PostgreSQL does with a warning, the
  # instrumenter is started twice (InstrumentationAlreadyStartedError).
  test "a block that rescued a reconnect which failed in its restore can nest a transaction" do
    lose_query = drop_begin = fail_connect = false
    @connection.define_singleton_method(:perform_query) do |raw_connection, intent|
      if lose_query && intent.processed_sql.start_with?("SELECT")
        lose_query = false
        drop_begin = true
        raise ActiveRecord::ConnectionFailed, "connection dropped"
      end
      super(raw_connection, intent)
    end
    @connection.define_singleton_method(:begin_db_transaction) do
      with_raw_connection(allow_retry: true, materialize_transactions: false) do
        if drop_begin
          drop_begin = false
          fail_connect = true
          raise ActiveRecord::ConnectionFailed, "connection dropped"
        end
      end
      super()
    end
    @connection.define_singleton_method(:reconnect) do
      raise ActiveRecord::ConnectionNotEstablished, "server is down" if fail_connect
      super()
    end

    @connection.transaction do
      @connection.materialize_transactions
      lose_query = true
      assert_raises(ActiveRecord::ConnectionNotEstablished) do
        @connection.execute("SELECT 1", allow_retry: true)
      end
      fail_connect = false
      assert_predicate @connection, :transaction_open?
      assert_not_predicate @connection.current_transaction, :dirty?

      @connection.transaction(requires_new: true) do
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
end
