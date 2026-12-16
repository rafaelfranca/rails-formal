# frozen_string_literal: true

# Replays on the real adapter the traces TLC finds for InstrumenterStarted
# (restart_unstarted.cfg and subscriber_restart_unstarted.cfg). Copy into activerecord/test/cases/ of a
# rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/restart_reconnect_test.rb
#
# The first needs an adapter without ROLLBACK AND CHAIN, as SQLite is. The
# assertions describe the behaviour a fix would give. Both findings are open:
# the tests fail on bdc5ca54357d, the merge of
# https://github.com/rails/rails/pull/60625, and on the commits before it.
require "cases/helper"

class RestartReconnectTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLE = "restart_reconnect"

  setup do
    @pool = ActiveRecord::Base.connection_pool
    @connection = @pool.send(:new_connection)
    @connection.define_singleton_method(:backoff) { |_| }
    @connection.connect!
    @connection.create_table(TABLE, force: true) { |t| t.integer :n }
  end

  teardown do
    ActiveSupport::Notifications.unsubscribe(@subscriber) if @subscriber
    @pool.with_connection { |connection| connection.drop_table(TABLE, if_exists: true) }
    @connection.disconnect!
  end

  # Without ROLLBACK AND CHAIN, RealTransaction#restart finishes the
  # instrumenter, sends ROLLBACK and calls materialize!, which sends BEGIN.
  # Between the two the transaction is still materialized? and its
  # instrumenter is not started. The ROLLBACK loses the connection. SQLite
  # sends it with allow_retry: true, so its retry reconnects, and restore!
  # calls incomplete!, which finishes the instrumenter again:
  # InstrumentationNotStartedError, and the connection is thrown away. Where
  # ROLLBACK is not retried, rollback_db_transaction rescues the error and
  # the BEGIN reconnects, with the same restore.
  test "a restart whose ROLLBACK loses the connection begins the transaction again" do
    skip "the adapter restarts with ROLLBACK AND CHAIN" if @connection.supports_restart_db_transaction?

    error = nil
    begin
      @connection.transaction do
        @connection.materialize_transactions
        @connection.transaction(requires_new: true) do
          assert_kind_of ActiveRecord::ConnectionAdapters::RestartParentTransaction, @connection.current_transaction
          drop_rollback_once
          raise ActiveRecord::Rollback
        end
        @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)")
        raise ActiveRecord::Rollback
      end
    rescue ActiveRecord::ConnectionFailed, ActiveRecord::ActiveRecordError => error
    end

    assert_not_kind_of ActiveRecord::ConnectionAdapters::TransactionInstrumenter::InstrumentationNotStartedError, error
    assert_not @connection.instance_variable_get(:@thrown_away), "the connection was thrown away"
    assert_equal 0, @pool.with_connection { |connection| connection.select_value("SELECT COUNT(*) FROM #{TABLE}") }
  end

  # A subscriber of transaction.active_record whose own statement deadlocks
  # when the outcome is :restart, and which rescues that. The
  # RestartParentTransaction was rolled back before the restart, and abort!
  # invalidates it again, so it is not completed when the block ends:
  # throw_away!, and incomplete! finishes an instrumenter that never started.
  #
  # SQLite does not roll back the transaction on a deadlock, so the test says
  # it does, and makes the deadlock up as the tests of #60608 do. On MariaDB
  # 11.4.13 with trilogy the block ends the same way.
  test "a deadlock rescued in the restart notification leaves the block its own exception" do
    @connection.define_singleton_method(:savepoint_errors_invalidate_transactions?) { true }
    connection = @connection
    @subscriber = ActiveSupport::Notifications.subscribe("transaction.active_record") do |event|
      if event.payload[:connection].equal?(connection) && event.payload[:outcome] == :restart
        begin
          connection.send(:with_raw_connection) do |raw_connection|
            raw_connection.execute("ROLLBACK")
            raise ActiveRecord::Deadlocked, "made-up deadlock"
          end
        rescue ActiveRecord::Deadlocked
        end
      end
    end

    error = nil
    begin
      @connection.transaction do
        @connection.materialize_transactions
        begin
          @connection.transaction(requires_new: true) do
            assert_kind_of ActiveRecord::ConnectionAdapters::RestartParentTransaction, @connection.current_transaction
            raise "leave the nested block"
          end
        rescue RuntimeError => error
        rescue ActiveRecord::ActiveRecordError => error
        end
        raise ActiveRecord::Rollback
      end
    rescue ActiveRecord::TransactionAborted
      # the outer block may well learn that its transaction is gone
    end

    assert_kind_of RuntimeError, error
    assert_not @connection.instance_variable_get(:@thrown_away), "the connection was thrown away"
  end

  private
    def drop_rollback_once
      dropped = false
      @connection.define_singleton_method(:perform_query) do |raw_connection, intent|
        if !dropped && intent.processed_sql.start_with?("ROLLBACK")
          dropped = true
          raise ActiveRecord::ConnectionFailed, "connection dropped"
        end
        super(raw_connection, intent)
      end
    end
end
