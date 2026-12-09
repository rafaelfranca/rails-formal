# frozen_string_literal: true

# Replays on the real adapter the trace TLC finds for Materializes
# (before_60298.cfg). Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/restore_begin_test.rb
#
# The assertions describe the fixed behaviour. The dropped BEGIN was fixed by
# https://github.com/rails/rails/pull/60298: the test fails on its parent
# commit (5257831119c1, the first parent of its merge 9f3d28820ffe).
require "cases/helper"

class RestoreBeginTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLE = "restore_begin"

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

  # restore! clears @materialized and sends BEGIN again. When that BEGIN is
  # dropped, reconnect! retries. Before the fix the retry found a transaction
  # that was not materialized and skipped it, nothing sent its BEGIN later,
  # and the writes of the block were committed at once. Since #59567 the
  # dropped BEGIN no longer reconnects by itself, which is what exposed this.
  test "a reconnect whose restoring BEGIN is dropped once sends it again" do
    drop_next_begin = false
    @connection.define_singleton_method(:begin_db_transaction) do
      with_raw_connection(allow_retry: true, materialize_transactions: false) do
        if drop_next_begin
          drop_next_begin = false
          raise ActiveRecord::ConnectionFailed, "connection dropped"
        end
      end
      super()
    end

    @connection.transaction do
      @connection.materialize_transactions
      drop_next_begin = true
      @connection.reconnect!(restore_transactions: true)

      assert_predicate @connection, :transaction_open?
      assert_predicate @connection.current_transaction, :materialized?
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
