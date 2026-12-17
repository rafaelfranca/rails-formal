# frozen_string_literal: true

# subscriber_release.cfg, ReleaseReachesSavepoint. Run as in subscriber_restore_test.rb.
# On 0f7a4a12049b the subscriber fails on the last SAVEPOINT of a restore.
# verify! marks the connection verified despite @needs_reconnect. Rolling
# back the unmaterialized inner block takes the only dirty transaction off
# the stack. The next commit skips verification and pops before reconnecting.
# SQLite rejects RELEASE SAVEPOINT on the new connection. Passes with
# designs/verify.diff (verify_restore.cfg).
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
