# frozen_string_literal: true

# Replays on the real pool the trace of stalled_59172_waiter.cfg, for
# NoWaiterBehindStalled. Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/stalled_maintenance_test.rb
#
# Open: the test asserts what should hold, so it fails on main (49f86d702664)
# and with rails/rails#59172 (5b8127060d0c on main). It passes once #remove
# wakes the waiting threads it leaves to maintenance (WakeOnRemove), as in
# 4aeb4a4d850d.
require "cases/helper"

class StalledMaintenanceTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 2, checkout_timeout: 1, reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    @pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)
  end

  teardown { @pool.disconnect! }

  # A checkout finds the pool full and nothing under maintenance. Before it
  # starts to wait, one connection is checked in and goes to maintenance,
  # which never returns: a connect to a server that does not answer. Then the
  # other connection is removed, as throw_away! and reap do. #remove counts
  # the maintenance as about to serve the waiting thread and makes no
  # connection for it, and nothing tells that thread that the pool has room:
  # it waits for its whole checkout_timeout, and establishes a connection then.
  test "a checkout waiting for a full pool gets a new connection when one is removed during maintenance" do
    first = @pool.checkout
    second = @pool.checkout

    # The pool starts this event between try_to_queue_for_background_connection
    # and the wait.
    listener = Object.new
    reached = Queue.new
    go_on = Queue.new
    listener.define_singleton_method(:start) do |_name, _id, _payload|
      reached << true
      go_on.pop(timeout: 5)
    end
    listener.define_singleton_method(:finish) { |_name, _id, _payload| }
    subscriber = ActiveSupport::Notifications.subscribe("checkout_wait.active_record", listener)

    waited = nil
    waiter = Thread.new do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      conn = @pool.checkout
      waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      conn
    end
    assert reached.pop(timeout: 5), "the checkout did not come to wait"
    @pool.synchronize do
      @pool.checkin(first)
      @pool.send(:checkout_for_maintenance, first)
    end
    go_on << true
    wait_until { @pool.num_waiting_in_queue == 1 }

    @pool.synchronize do
      @pool.remove(second)
      assert_equal 1, @pool.stat[:connections], "the pool has room"
    end

    assert waiter.join(5), "the waiting checkout did not finish"
    got = waiter.value

    assert_equal 2, @pool.stat[:connections]
    assert_operator waited, :<, 0.5, "the checkout waited for its timeout, in a pool with room"
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    waiter&.kill&.join(5)
    @pool.send(:return_from_maintenance, first) if first
    second&.disconnect!
  end

  private
    def wait_until
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until yield
        raise "timed out" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.01
      end
    end
end
