# frozen_string_literal: true

# Reproduces on the real pool the trace TLC finds for NoReaperLockCycle
# (reaper_lock_deadlock.cfg). Copy into activerecord/test/cases/ of a
# rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/reaper_lock_deadlock_test.rb
#
# The assertions describe the hazard, so the test passes while it exists
# (rails/rails e9963dc86d3). https://github.com/rails/rails/pull/60263
# proposes a fix; with it the test fails.
require "cases/helper"

class ReaperLockDeadlockTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 2, checkout_timeout: 0.1, reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    @pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)
  end

  # A thread inside the pinned connection's lock, as inside a transaction on
  # it, calls a group operation, which takes the reaper lock. Another
  # thread's disconnect has the reaper lock and waits for the connection's
  # lock, to call disconnect! on the pinned connection.
  test "a group operation inside the pinned connection's lock and a disconnect in another thread deadlock" do
    @pool.pin_connection!(true)
    connection = @pool.checkout
    lock = connection.lock

    has_lock = Queue.new
    go = Queue.new
    holder = Thread.new do
      lock.synchronize do
        has_lock << true
        raise "the holder was not let go" unless go.pop(timeout: 5)
        @pool.clear_reloadable_connections
      end
    end
    assert has_lock.pop(timeout: 5), "the holder did not take the lock"

    waiting = Queue.new
    lock.define_singleton_method(:synchronize) do |&block|
      waiting << Thread.current
      super(&block)
    end
    disconnecter = Thread.new { @pool.disconnect }
    assert_same disconnecter, waiting.pop(timeout: 5), "disconnect did not ask for the lock"

    go << true

    # 5 times the timeout of a group operation, which is twice checkout_timeout
    assert_nil holder.join(1), "the group operation inside the lock finished"
    assert_nil disconnecter.join(0), "disconnect finished"
    assert_equal "sleep", holder.status
    assert_equal "sleep", disconnecter.status
  ensure
    go&.close
    holder&.kill&.join(5)
    disconnecter&.kill&.join(5)
    @pool.unpin_connection! if @pool.instance_variable_get(:@pinned_connection)
    @pool.disconnect!
  end
end
