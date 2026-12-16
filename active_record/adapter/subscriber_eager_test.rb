# frozen_string_literal: true

# Replays on the real adapter the trace TLC finds for NoAutocommit
# (subscriber_eager_autocommits.cfg). Copy into activerecord/test/cases/ of a
# rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/subscriber_eager_test.rb
#
# The assertions describe the behaviour a fix would give. The finding is
# open: the test fails on bdc5ca54357d, the merge of
# https://github.com/rails/rails/pull/60625, and on the commits before it.
require "cases/helper"

class SubscriberEagerTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLE = "subscriber_eager"

  setup do
    @connection = ActiveRecord::Base.connection_pool.send(:new_connection)
    @connection.connect!
    @connection.create_table(TABLE, force: true) { |t| t.integer :n }
  end

  teardown do
    ActiveSupport::Notifications.unsubscribe(@subscriber) if @subscriber
    @connection.reconnect!
    @connection.drop_table(TABLE, if_exists: true)
    @connection.disconnect!
  end

  # Without lazy transactions, as after raw_connection, begin_transaction
  # calls materialize! before it pushes the transaction. A subscriber of
  # start_transaction.active_record whose own statement deadlocks, and which
  # rescues that, runs in between: abort! finds an empty @stack and
  # invalidates nothing, so nothing raises TransactionAborted, and the block
  # runs on a server that rolled its transaction back.
  #
  # SQLite does not roll back the transaction on a deadlock, so the test says
  # it does, and makes the deadlock up as the tests of #60608 do. On MariaDB
  # 11.4.13 with trilogy the same scenario commits the row.
  test "a statement is not sent after the start notification of an eager transaction rescued a deadlock" do
    @connection.define_singleton_method(:savepoint_errors_invalidate_transactions?) { true }
    @connection.disable_lazy_transactions! # as raw_connection does
    connection = @connection
    @subscriber = ActiveSupport::Notifications.subscribe("start_transaction.active_record") do |event|
      if event.payload[:connection].equal?(connection)
        begin
          connection.send(:with_raw_connection) do |raw_connection|
            raw_connection.execute("ROLLBACK")
            raise ActiveRecord::Deadlocked, "made-up deadlock"
          end
        rescue ActiveRecord::Deadlocked
        end
      end
    end

    sent = false
    assert_raises(ActiveRecord::TransactionAborted) do
      @connection.transaction do
        @connection.execute("INSERT INTO #{TABLE} (n) VALUES (1)")
        sent = true
      end
    end

    assert_not sent, "the statement was sent in a transaction the server rolled back"
    assert_equal 0, rows, "the insert was committed"
  end

  private
    def rows
      ActiveSupport::Notifications.unsubscribe(@subscriber)
      @connection.reconnect!
      @connection.select_value("SELECT COUNT(*) FROM #{TABLE}")
    end
end
