# frozen_string_literal: true

# Replays on the real adapter the trace TLC finds for ReleaseReachesSavepoint
# (before_60597.cfg). Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/savepoint_release_test.rb
#
# The assertions describe what should hold, so the test passes on rails/rails
# a42d5fc731f7, the merge of https://github.com/rails/rails/pull/60597, and
# fails on its first parent 1540b32b617f. It fails before
# https://github.com/rails/rails/pull/60562 too, which keeps the transactions
# of a block when a reconnect fails: the block commits through the
# TransactionManager it began in, whichever one the adapter has.
require "cases/helper"

class SavepointReleaseTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    @connection = ActiveRecord::Base.connection_pool.send(:new_connection)
    @connection.define_singleton_method(:backoff) { |_| }
    @connection.connect!
    # what was sent, one list for each connection
    @sent = [[]]
    @subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      @sent.last << payload[:sql] if payload[:connection].equal?(@connection)
    end
  end

  teardown do
    ActiveSupport::Notifications.unsubscribe(@subscriber)
    @connection.disconnect!
  end

  # Both transactions are materialized and clean. The reconnect fails, the
  # block keeps its transactions (#60562), and the inner block rescues the
  # error and returns. commit_transaction pops the savepoint before it sends
  # RELEASE SAVEPOINT; that query finds no connection and a stack it can
  # restore, so it connects, and the restore sends BEGIN for the one
  # transaction left. RELEASE SAVEPOINT then goes to a connection that never
  # got the SAVEPOINT, and the block raises StatementInvalid where a
  # connection error was due.
  test "the RELEASE SAVEPOINT of a block that rescued a failed reconnect is not sent to a connection without the savepoint" do
    assert_sent_where_begun do
      @connection.transaction(joinable: false) do
        @connection.transaction(requires_new: true) do
          @connection.materialize_transactions
          fail_to_reconnect
        end
      end
    end
  end

  # The same with one transaction: its COMMIT goes to a connection that never
  # got the BEGIN. SQLite raises; PostgreSQL and MySQL answer with a warning,
  # so the statements sent are what shows it there. The transaction was
  # clean, so nothing is lost.
  test "the COMMIT of a block that rescued a failed reconnect is not sent to a connection without the transaction" do
    assert_sent_where_begun do
      @connection.transaction do
        @connection.materialize_transactions
        fail_to_reconnect
      end
    end
  end

  private
    # a query that may be retried loses the connection, and no connect succeeds
    def fail_to_reconnect
      lose_query = true
      fail_connect = false
      @connection.define_singleton_method(:perform_query) do |raw_connection, intent|
        if lose_query
          lose_query = false
          fail_connect = true
          raise ActiveRecord::ConnectionFailed, "connection dropped"
        end
        super(raw_connection, intent)
      end
      sent = @sent
      @connection.define_singleton_method(:reconnect) do
        raise ActiveRecord::ConnectionNotEstablished, "server is down" if fail_connect
        super().tap { sent << [] }
      end
      assert_raises(ActiveRecord::ConnectionNotEstablished) do
        @connection.execute("SELECT 1", allow_retry: true)
      end
      fail_connect = false
      assert_not_predicate @connection.current_transaction, :dirty?
    end

    # The block raises no error but a connection error, and on the last
    # connection every COMMIT follows a BEGIN, and every RELEASE SAVEPOINT the
    # SAVEPOINT it names.
    def assert_sent_where_begun
      error = nil
      begin
        yield
      rescue ActiveRecord::ActiveRecordError => error
      end

      assert error.nil? || error.is_a?(ActiveRecord::ConnectionFailed) || error.is_a?(ActiveRecord::ConnectionNotEstablished),
        "the block raised #{error.class}: #{error&.message}"

      sent = @sent.last
      ends = sent.each_index.select { |i| sent[i].match?(/\A(COMMIT|RELEASE SAVEPOINT)\b/i) }
      assert_not_empty ends, "nothing was committed on the last connection: #{sent.inspect}"
      ends.each do |i|
        begun = sent[i][/\ARELEASE (SAVEPOINT \w+)/i, 1] || /\ABEGIN\b/i
        assert sent.first(i).grep(begun).any?, "#{sent[i]} was sent to a connection without its #{begun.is_a?(String) ? begun : "BEGIN"}: #{sent.inspect}"
      end
    end
end
