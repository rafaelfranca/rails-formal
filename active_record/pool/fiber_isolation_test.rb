# frozen_string_literal: true

# Replays and reproduces on the real pool the traces TLC finds with
# FiberIsolation (before_60259.cfg and fibers_abandoned.cfg). Copy into
# activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/fiber_isolation_test.rb
#
# The bias under fiber isolation (before_60259.cfg) was fixed by
# https://github.com/rails/rails/pull/60259: its test describes the fixed
# behaviour, so it fails on that pull request's parent commit (5874ecc9e04,
# the first parent of its merge 4d209c3ac58). The abandoned fiber
# (fibers_abandoned.cfg) is still a hazard: its test describes it, so it
# passes while the hazard exists.
require "cases/helper"

class FiberIsolationTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    @isolation_level = ActiveSupport::IsolatedExecutionState.isolation_level
    @pools = []
  end

  teardown do
    @pools.each(&:disconnect!)
    ActiveSupport::IsolatedExecutionState.isolation_level = @isolation_level
  end

  # A disconnect that waits for a connection is served before the threads that
  # were already waiting (BiasableQueue).
  test "under thread isolation, disconnect goes ahead of a waiting checkout" do
    assert_equal :disconnected, disconnect_behind_a_waiting_checkout(:thread)
  end

  # Before #60259 BiasedConditionVariable compared Thread.current with the
  # execution context, which is a Fiber here, so it preferred nobody and the
  # disconnect waited behind the checkout and timed out. Now it compares the
  # execution context.
  test "under fiber isolation, disconnect goes ahead of a waiting checkout" do
    assert_equal :disconnected, disconnect_behind_a_waiting_checkout(:fiber)
  end

  # reap takes back the connections of owners that are not alive?. A thread
  # that ended is not; a fiber that was abandoned while suspended still is.
  test "under thread isolation, the connection of a thread that ended is reaped" do
    pool = new_pool(:thread)
    Thread.new { pool.lease_connection }.join

    assert_equal 1, pool.stat[:dead]
    pool.reap
    assert_equal({ busy: 0, dead: 0 }, pool.stat.slice(:busy, :dead))
    pool.checkin(pool.checkout)
  end

  test "under fiber isolation, the connection of an abandoned fiber is never reaped" do
    pool = new_pool(:fiber)
    Thread.new do
      Fiber.new do
        pool.lease_connection
        Fiber.yield
      end.resume
    end.join # the thread ended, and nothing can resume the fiber

    pool.reap
    assert_equal({ busy: 1, dead: 0, idle: 0 }, pool.stat.slice(:busy, :dead, :idle))
    assert_raises(ActiveRecord::ConnectionTimeoutError) { pool.checkout }
  end

  private
    def new_pool(isolation_level)
      ActiveSupport::IsolatedExecutionState.isolation_level = isolation_level
      config = ActiveRecord::Base.connection_pool.db_config
      db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
        config.env_name, config.name,
        config.configuration_hash.merge(max_connections: 1, checkout_timeout: 0.3, reaping_frequency: nil)
      )
      pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
      ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config).tap { |pool| @pools << pool }
    end

    def disconnect_behind_a_waiting_checkout(isolation_level)
      pool = new_pool(isolation_level)
      conn = pool.checkout
      done = Queue.new

      first = Thread.new { pool.with_connection { done.pop(timeout: 5) } }
      wait_until { pool.num_waiting_in_queue == 1 }

      result = nil
      second = Thread.new do
        pool.disconnect
        result = :disconnected
      rescue ActiveRecord::ExclusiveConnectionTimeoutError => error
        result = error.class
      ensure
        done << true
      end
      wait_until { pool.num_waiting_in_queue == 2 }

      pool.checkin(conn)
      [first, second].each { |thread| assert thread.join(5), "a thread did not finish" }
      result
    ensure
      first&.kill&.join(5)
      second&.kill&.join(5)
    end

    def wait_until
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until yield
        raise "timed out" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        Thread.pass
      end
    end
end
