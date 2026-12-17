# frozen_string_literal: true

# RestartPaired: a raising finish subscriber must not leave a parent
# without its next event. restart_unpaired.cfg is the mutation. Run as in
# restart_subscriber_test.rb. Fails on 0f7a4a12049b and 6107535d87e with
# InstrumentationNotStartedError, passes on 3e5d61db762 and c845dd035ab.
require "cases/helper"

class RestartRaisesTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  [true, false].each do |root|
    test "a raising restart subscriber leaves the #{root ? 'real' : 'savepoint'} parent's event started" do
      connection = ActiveRecord::Base.lease_connection
      outcomes = []
      callback = lambda do |event|
        if event.payload[:connection].equal?(connection)
          outcomes << event.payload[:outcome]
          raise "subscriber" if event.payload[:outcome] == :restart
        end
      end
      run = lambda do
        connection.materialize_transactions
        error = assert_raises(RuntimeError) do
          connection.transaction(requires_new: true) { raise ActiveRecord::Rollback }
        end
        assert_equal "subscriber", error.message
      end

      ActiveSupport::Notifications.subscribed(callback, "transaction.active_record") do
        connection.transaction(joinable: root) do
          if root
            run.call
          else
            connection.transaction(requires_new: true) { run.call }
          end
        end
      end
      assert_equal (root ? [:restart, :commit] : [:restart, :commit, :commit]), outcomes
    ensure
      connection.pool.release_connection
    end
  end
end
