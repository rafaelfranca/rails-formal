# frozen_string_literal: true

# Reproduces on the real adapter the trace TLC finds for NoInternalError
# (restore_twice.cfg). Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/restore_twice_test.rb
#
# The assertions describe what happens today (rails/rails 2a50fce994f9), so
# the test passes while the hazard exists.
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
  # @has_unmaterialized_transactions set. A restore then calls
  # create_savepoint, whose materialize_transactions finds the flag and
  # materializes the savepoint being restored. Back in restore!, it is
  # materialized again: a second SAVEPOINT, and materialize! raises.
  test "a restore after a lazy transaction rolled back materializes a savepoint twice" do
    sent = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| sent << payload[:sql] }

    @connection.begin_transaction(joinable: false)
    @connection.begin_transaction(joinable: false)
    @connection.materialize_transactions
    @connection.transaction(requires_new: true) { raise ActiveRecord::Rollback }

    sent.clear
    error = assert_raises(ActiveRecord::ConnectionAdapters::TransactionInstrumenter::InstrumentationAlreadyStartedError) do
      @connection.reconnect!(restore_transactions: true) # as verify! does
    end

    assert_equal 0, @connection.open_transactions
    assert_match(/already started/, error.message)
    assert_equal 2, sent.count("SAVEPOINT active_record_1")
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end
end
