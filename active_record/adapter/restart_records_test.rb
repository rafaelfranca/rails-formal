# frozen_string_literal: true

# RecordsRolledBack. A record saved in a nested block that restarts its
# parent, and a :restart subscriber that raises. Run as in
# restart_subscriber_test.rb. restart_records_skipped.cfg is the mutation.
# Fails on 0f7a4a12049b with InstrumentationNotStartedError, on 3e5d61db762
# with the record still persisted?, passes on c845dd035ab.
require "cases/helper"
require "minitest/mock"

class RestartRecordsTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLE = "restart_records"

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
    @connection.drop_table(TABLE, if_exists: true)
    @connection.pool.release_connection
  end

  [true, false].each do |real|
    test "a raising restart subscriber leaves the #{real ? 'real' : 'savepoint'} child's record rolled back" do
      record = nil
      error = nil
      connection = @connection
      raising = lambda do |event|
        if event.payload[:connection].equal?(connection) && event.payload[:outcome] == :restart
          raise "subscriber"
        end
      end

      nested = lambda do
        connection.materialize_transactions
        begin
          connection.transaction(requires_new: true) do
            record = @model.create!(n: 1)
            raise ActiveRecord::Rollback
          end
        rescue RuntimeError, ActiveRecord::ActiveRecordError => error
        end
      end

      ActiveSupport::Notifications.subscribed(raising, "transaction.active_record") do
        with_rollback_and_chain do
          connection.transaction(joinable: real) do
            real ? nested.call : connection.transaction(requires_new: true) { nested.call }
          end
        end
      rescue ActiveRecord::ActiveRecordError => error
      end

      assert_equal "subscriber", error&.message
      assert_not @model.exists?(n: 1)
      assert_not_predicate record, :persisted?
      assert_equal [:rollback], @callbacks
    end
  end

  private
    def with_rollback_and_chain(&block)
      return yield if @connection.supports_restart_db_transaction?

      restart = -> { @connection.rollback_db_transaction; @connection.begin_db_transaction }
      @connection.stub(:supports_restart_db_transaction?, true) do
        @connection.stub(:restart_db_transaction, restart, &block)
      end
    end
end
