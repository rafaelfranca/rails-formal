# frozen_string_literal: true

# Replays the restart subscriber writes reported in
# https://github.com/rails/rails/pull/60655. Copy into activerecord/test/cases/
# of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/restart_subscriber_test.rb
#
# subscriber_restart_write.cfg (RestartKeepsWrite), subscriber_restart_record.cfg
# (RecordOnParent) and pr_60655_savepoint.cfg. All three fail on 0f7a4a12049b,
# the merge of #60658, where the subscriber runs while the rolled-back child is
# still current. On 6107535d87e the savepoint case still fails. All pass on
# c845dd035ab.
require "cases/helper"
require "minitest/mock"

class RestartSubscriberTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLE = "restart_subscriber"

  setup do
    @connection = ActiveRecord::Base.lease_connection
    @connection.create_table(TABLE, force: true) { |t| t.integer :n }

    callbacks = @callbacks = []
    @model = Class.new(ActiveRecord::Base) do
      self.table_name = TABLE
      after_commit { callbacks << :commit }
      after_rollback { callbacks << :rollback }
    end
  end

  teardown do
    ActiveSupport::Notifications.unsubscribe(@subscriber) if @subscriber
    @connection.drop_table(TABLE, if_exists: true)
    @connection.pool.release_connection
  end

  # The restart subscriber writes in the new database transaction, but the
  # adapter dirties the child. The clean parent can be restarted again, and
  # the second rollback wipes the row even though the parent commits.
  test "a restart subscriber write survives a second nested rollback" do
    write_on_restart

    with_rollback_and_chain do
      @connection.transaction do
        @connection.materialize_transactions
        restart_parent
        @connection.transaction(requires_new: true) { raise ActiveRecord::Rollback }
      end
    end

    assert_not_nil @record
    assert @model.exists?(@record.id), "the second rollback wiped the subscriber's write"
  end

  # Without a second rollback the row commits, but rolling back the child
  # runs the wrong callback and resets the record's persisted state.
  test "a restart subscriber record commits with its parent" do
    write_on_restart

    with_rollback_and_chain do
      @connection.transaction do
        @connection.materialize_transactions
        restart_parent
      end
    end

    assert_not_nil @record
    assert @model.exists?(n: 1)
    assert_equal [:commit], @callbacks
    assert_predicate @record, :persisted?
  end

  # A nonjoinable root gives its joinable child a real savepoint. The child
  # is clean, so a grandchild rolls back by restarting it, this time with
  # ROLLBACK TO SAVEPOINT. The notification must run after that rollback.
  test "a restart subscriber write survives a savepoint restart" do
    write_on_restart

    @connection.transaction(joinable: false) do
      @connection.transaction(requires_new: true) do
        assert_kind_of ActiveRecord::ConnectionAdapters::SavepointTransaction, @connection.current_transaction
        @connection.materialize_transactions
        restart_parent
      end
    end

    assert_not_nil @record
    assert @model.exists?(n: 1), "ROLLBACK TO SAVEPOINT wiped the subscriber's write"
  end

  private
    def write_on_restart
      written = false
      @subscriber = ActiveSupport::Notifications.subscribe("transaction.active_record") do |event|
        if !written && event.payload[:connection].equal?(@connection) && event.payload[:outcome] == :restart
          written = true
          @record = @model.create!(n: 1)
        end
      end
    end

    def restart_parent
      @connection.transaction(requires_new: true) do
        assert_kind_of ActiveRecord::ConnectionAdapters::RestartParentTransaction, @connection.current_transaction
        raise ActiveRecord::Rollback
      end
    end

    def with_rollback_and_chain(&block)
      return yield if @connection.supports_restart_db_transaction?

      # Emulate ROLLBACK AND CHAIN on SQLite, as in the Rails instrumentation tests.
      restart = -> { @connection.rollback_db_transaction; @connection.begin_db_transaction }
      @connection.stub(:supports_restart_db_transaction?, true) do
        @connection.stub(:restart_db_transaction, restart, &block)
      end
    end
end
