# frozen_string_literal: true

# Replays on the real adapter the trace TLC finds for NoInternalError
# (before_60330.cfg). Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/restore_twice_test.rb
#
# The assertions describe the fixed behaviour. The second SAVEPOINT was
# fixed by https://github.com/rails/rails/pull/60330: the test fails on the
# first parent of its merge 6c42c93d13ca, da433622f540, where the restore
# raises InstrumentationAlreadyStartedError.
require "cases/helper"

class RestoreTwiceTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    @connection = ActiveRecord::Base.connection_pool.send(:new_connection)
    @connection.connect!
  end

  teardown do
    @connection.disconnect!
  end

  # A block that begins a transaction and rolls back before any query leaves
  # @has_unmaterialized_transactions set. Before #60330 a restore called
  # create_savepoint, whose materialize_transactions found the flag and
  # materialized the savepoint being restored; back in restore!, it was
  # materialized again: a second SAVEPOINT, and materialize! raised.
  test "a restore after a lazy transaction rolled back sends the savepoint's SAVEPOINT once" do
    sent = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| sent << payload[:sql] }

    @connection.begin_transaction(joinable: false)
    @connection.begin_transaction(joinable: false)
    @connection.materialize_transactions
    @connection.transaction(requires_new: true) { raise ActiveRecord::Rollback }

    sent.clear
    @connection.reconnect!(restore_transactions: true) # as verify! does

    assert_equal 1, sent.count("SAVEPOINT active_record_1")
    assert_equal 2, @connection.open_transactions
    assert_predicate @connection.current_transaction, :materialized?
    @connection.rollback_transaction
    @connection.rollback_transaction
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end
end
