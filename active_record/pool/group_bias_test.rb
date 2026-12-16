# frozen_string_literal: true

# Replays on the real pool the trace of before_59172_lost_signal.cfg, for
# NoLostSignal: a signal lost to the bias of a group operation whose wait
# behind maintenance ran out. Copy into activerecord/test/cases/ of a
# rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/group_bias_test.rb
#
# The test asserts the fixed behaviour. It passes on the merge of
# rails/rails#59172 (bf7957a6acc4), and fails with the first commit of that
# pull request alone (959824be56), which has no change to
# BiasedConditionVariable. On the first parent of the merge (aad9b0aff4c7)
# the wait of the disconnect raises instead of running out, and the test
# fails earlier: the disconnect never reaps.
require "cases/helper"

class GroupBiasTest < ActiveRecord::TestCase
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

  # One connection is under maintenance that does not return, the other is
  # held by a thread that ends. A disconnect waits behind the maintenance, in
  # BiasedConditionVariable#wait, which counts it; a checkout waits for the
  # full pool. With #59172 the wait of the disconnect runs out without an
  # exception, and nothing takes it out of that count. Its reap checks the
  # dead thread's connection in, and the signal of that checkin goes to the
  # condition nobody waits on. The disconnect cannot take the connection
  # either, since a thread waits, so it waits again: the checkout sleeps with
  # a connection in the queue until the disconnect gives up.
  test "a checkout is signalled for the connection a waiting disconnect reaps" do
    maintained = @pool.checkout
    stop = Queue.new
    holder = Thread.new { @pool.checkout.select_value("SELECT 1"); stop.pop }
    wait_until { @pool.stat[:busy] == 2 }
    @pool.synchronize do
      @pool.checkin(maintained)
      @pool.send(:checkout_for_maintenance, maintained)
    end
    sleep 1.5 # the disconnect has 2 s: the maintenance counts as stalled for it 0.5 s in

    disconnecter = Thread.new do
      @pool.disconnect
    rescue ActiveRecord::ExclusiveConnectionTimeoutError
    end
    wait_until { @pool.num_waiting_in_queue == 1 }
    got = nil
    waiter = Thread.new { got = @pool.checkout(10) }
    wait_until { @pool.num_waiting_in_queue == 2 }
    holder.kill.join

    # the wait of the disconnect runs out 0.5 s in, and it reaps
    idle = false
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.2
    until got || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      idle ||= @pool.stat[:idle] == 1
      sleep 0.01
    end

    assert got, idle ? "a connection sat in the queue while two threads waited for one" : "the disconnect never reaped the dead thread's connection"
  ensure
    disconnecter&.join(5)
    waiter&.join(5)
    @pool.send(:return_from_maintenance, maintained) if maintained
  end

  private
    def wait_until(message = "timed out")
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until yield
        raise message if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.01
      end
    end
end
