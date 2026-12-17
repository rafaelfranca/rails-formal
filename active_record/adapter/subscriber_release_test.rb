# frozen_string_literal: true

# before_60673.cfg, ReleaseReachesSavepoint. Run as in subscriber_restore_test.rb.
# A subscriber loses the connection during restore. verify! marks the
# connection verified despite @needs_reconnect. After the only dirty block
# rolls back, the next commit skips verification and pops before reconnecting.
# Passes on #60673 (8fc27e1a5a2); fails on its first parent ca1c06298ac.
# SQLite reports a missing savepoint; the rollback after the failed release
# reports the same error.
require "cases/helper"

class SubscriberReleaseTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  test "a savepoint release reconnects before the pop after a restore subscriber lost the connection" do
    connection = ActiveRecord::Base.connection_pool.send(:new_connection)
    connection.transaction(joinable: false) do
      connection.transaction(joinable: false, requires_new: true) do
        connection.materialize_transactions
        connection.transaction(requires_new: true) do
          starts = 0
          subscriber = ActiveSupport::Notifications.subscribe("start_transaction.active_record") do |event|
            next unless event.payload[:connection].equal?(connection)
            starts += 1
            if starts == 2
              begin
                connection.execute("SELECT 42")
              rescue ActiveRecord::ConnectionFailed
              end
            end
          end
          connection.define_singleton_method(:perform_query) do |raw, intent|
            raise ActiveRecord::ConnectionFailed, "lost" if intent.processed_sql == "SELECT 42"
            super(raw, intent)
          end
          connection.instance_variable_set(:@needs_reconnect, true)
          connection.verify!
          assert_equal 2, starts
          raise ActiveRecord::Rollback
        ensure
          ActiveSupport::Notifications.unsubscribe(subscriber)
        end
      end
    end
  ensure
    connection&.disconnect!
  end
end
