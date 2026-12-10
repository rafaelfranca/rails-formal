# frozen_string_literal: true

# Replays on the real adapter the trace TLC finds for NoAutocommit
# (before_60351.cfg). Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/dirty_verify_test.rb
#
# The assertions describe the fixed behaviour. verify! in a dirty transaction
# was fixed by https://github.com/rails/rails/pull/60351:
# reconnect!(restore_transactions: true) raises ConnectionFailed when the
# transaction already sent queries. The tests fail on the first parent of its
# merge 0ee00c2d630e, ccf0964f6cda, where verify! reconnected without the
# transactions and returned, and the next INSERT was committed at once.
require "cases/helper"

class DirtyVerifyTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLE = "dirty_verify"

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

  # The INSERT dirtied the transaction, so a new connection cannot restore it.
  # verify! raises and leaves the transaction open, and the block rolls it
  # back. Before #60351 verify! returned with no transaction open, the second
  # INSERT was committed at once, and the block's COMMIT raised
  # StatementInvalid with that row left in the table.
  test "verify! in a dirty transaction on a dead connection raises" do
    assert_raises(ActiveRecord::ConnectionFailed) do
      @connection.transaction do
        insert 1
        kill
        @connection.verify!
        insert 2
      end
    end

    assert_rows 0
  end

  # verify! gets there through reconnect!, which raises. Before #60351 it
  # returned with no transaction open.
  test "reconnect!(restore_transactions: true) in a dirty transaction raises" do
    @connection.transaction do
      insert 1
      kill
      assert_raises(ActiveRecord::ConnectionFailed) { @connection.reconnect!(restore_transactions: true) }
      assert_predicate @connection, :transaction_open?
      assert_raises(ActiveRecord::ConnectionNotEstablished) { insert 2 }
      raise ActiveRecord::Rollback
    end

    assert_rows 0
  end

  # Before #60351 verify! dropped both transactions, the INSERT after it was
  # committed at once, and the inner block's RELEASE SAVEPOINT raised
  # StatementInvalid.
  test "verify! in a nested dirty transaction on a dead connection raises" do
    assert_raises(ActiveRecord::ConnectionFailed) do
      @connection.transaction do
        insert 1
        @connection.transaction(requires_new: true) do
          insert 2
          kill
          @connection.verify!
          insert 3
        end
      end
    end

    assert_rows 0
  end

  private
    def insert(n)
      @connection.execute("INSERT INTO #{TABLE} (n) VALUES (#{n})")
    end

    def kill
      @connection.instance_variable_get(:@raw_connection).close
    end

    def assert_rows(count)
      @connection.reconnect!
      assert_equal count, @connection.select_value("SELECT COUNT(*) FROM #{TABLE}")
    end
end
