# frozen_string_literal: true

# Replays on the real adapter the traces TLC finds for TxKept
# (subscriber_restore_drops.cfg) and NoAutocommit
# (subscriber_restore_autocommits.cfg). Copy into activerecord/test/cases/ of
# a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/subscriber_restore_test.rb
#
# The assertions describe the behaviour a fix would give. Both findings are
# open: the tests fail on bdc5ca54357d, the merge of
# https://github.com/rails/rails/pull/60625, and on the commits before it.
require "cases/helper"

class SubscriberRestoreTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLE = "subscriber_restore"

  setup do
    @connection = ActiveRecord::Base.connection_pool.send(:new_connection)
    @connection.define_singleton_method(:backoff) { |_| }
    @connection.connect!
    @connection.create_table(TABLE, force: true) { |t| t.integer :n }
    @armed = false
  end

  teardown do
    ActiveSupport::Notifications.unsubscribe(@subscriber) if @subscriber
    @connection.reconnect!
    @connection.drop_table(TABLE, if_exists: true)
    @connection.disconnect!
  end

  # restore! sends the BEGIN of the real transaction and instruments
  # start_transaction.active_record. A subscriber that writes there dirties
  # the savepoint above it, in the middle of the restore. The SAVEPOINT of
  # that restore is dropped, the retry of reconnect! finds a dirty
  # transaction, restores nothing and returns with no transaction open.
  test "a write from the start notification of a restore does not make a retried reconnect drop the transactions" do
    subscribe { @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)") }

    open = nil
    error = nil
    begin
      @connection.transaction(joinable: false) do
        @connection.transaction(requires_new: true) do
          assert_kind_of ActiveRecord::ConnectionAdapters::SavepointTransaction, @connection.current_transaction
          @connection.materialize_transactions

          drop_savepoint_once
          @armed = true
          @connection.reconnect!(restore_transactions: true) # as verify! does after a failed query
          open = @connection.open_transactions
          @connection.execute("INSERT INTO #{TABLE} (n) VALUES (2)")
        end
        raise ActiveRecord::Rollback
      end
    rescue ActiveRecord::ConnectionFailed => error
      # a reconnect that raises, as inside a dirty transaction, is fine too
    end

    assert_equal 2, open, "the reconnect returned without the transactions" unless error
    assert_equal 0, rows, "an insert was committed"
  end

  # The same notification, with a subscriber whose own statement deadlocks,
  # which it rescues. On MySQL the server rolled the whole transaction back,
  # and the transactions are aborted. The statement that reconnected passed
  # raise_if_aborted before the restore, and is sent: it autocommits.
  #
  # SQLite does not roll back the transaction on a deadlock, so the test says
  # it does, and makes the deadlock up as the tests of #60608 do. On MariaDB
  # 11.4.13 with trilogy the same scenario commits the row, with the
  # connection killed from another one in place of reconnect!.
  test "a statement is not sent after the start notification of a restore rescued a deadlock" do
    @connection.define_singleton_method(:savepoint_errors_invalidate_transactions?) { true }
    connection = @connection
    subscribe do
      connection.send(:with_raw_connection) do |raw_connection|
        raw_connection.execute("ROLLBACK")
        raise ActiveRecord::Deadlocked, "made-up deadlock"
      end
    rescue ActiveRecord::Deadlocked
    end

    sent = false
    assert_raises(ActiveRecord::TransactionAborted) do
      @connection.transaction do
        @connection.materialize_transactions

        # the connection was lost, and the transaction is clean: the next
        # statement reconnects and restores it
        @connection.instance_variable_set(:@verified, false)
        @connection.instance_variable_set(:@last_activity, nil)
        @connection.instance_variable_set(:@needs_reconnect, true)
        @armed = true
        @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)")
        sent = true
      end
    end

    assert_not sent, "the statement was sent in a transaction that is aborted"
    assert_equal 0, rows, "the insert was committed"
  end

  private
    def rows
      @connection.reconnect!
      @connection.select_value("SELECT COUNT(*) FROM #{TABLE}")
    end

    def subscribe(&block)
      @subscriber = ActiveSupport::Notifications.subscribe("start_transaction.active_record") do |event|
        if @armed && event.payload[:connection].equal?(@connection)
          @armed = false
          block.call
        end
      end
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
