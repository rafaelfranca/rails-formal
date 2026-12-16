# frozen_string_literal: true

# Replays on the real pool the trace of before_59172_spurious.cfg, for
# NoLostSignal. Copy into activerecord/test/cases/ of a rails/rails checkout
# and run:
#
#   cd activerecord && bin/test test/cases/spurious_wakeup_bias_test.rb
#
# The test asserts the fixed behaviour. It fails on aad9b0aff4c7, and passes
# on the merge of rails/rails#59172 (bf7957a6acc4), whose
# BiasedConditionVariable counts a wait that was not signalled out again.
require "cases/helper"

class SpuriousWakeupBiasTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 2, checkout_timeout: 2, reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    @pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)
  end

  teardown { @pool.disconnect! }

  # Two threads hold the two connections. A disconnect waits for them, in
  # BiasedConditionVariable#wait, which counts it, and a checkout waits for
  # the full pool. The wait of the disconnect returns with no signal, as
  # ConditionVariable#wait may: here Thread#wakeup does it. wait_poll finds
  # the queue empty and waits again, and the disconnect is counted twice.
  # The second holder ends, the first checks in, and the disconnect takes that
  # connection. Then it reaps the connection of the thread that ended, and
  # the signal of that checkin goes to the condition of the disconnect, which
  # is not waiting. It cannot take the connection either, since a thread waits, so
  # it waits again: the checkout sleeps with a connection in the queue until
  # the disconnect gives up.
  test "a checkout is signalled for the connection a disconnect reaps after its wait returned early" do
    release = Queue.new
    stop = Queue.new
    first = Thread.new { conn = @pool.checkout; conn.select_value("SELECT 1"); release.pop; @pool.checkin(conn) }
    second = Thread.new { @pool.checkout.select_value("SELECT 1"); stop.pop }
    wait_until { @pool.stat[:busy] == 2 }

    disconnecter = Thread.new do
      @pool.disconnect
    rescue ActiveRecord::ExclusiveConnectionTimeoutError
    end
    wait_until { @pool.num_waiting_in_queue == 1 }
    got = nil
    waiter = Thread.new { got = @pool.checkout(10) }
    wait_until { @pool.num_waiting_in_queue == 2 }

    wait_until { disconnecter.status == "sleep" }
    disconnecter.wakeup
    sleep 0.3 # it waits again; the disconnect has 4 s in all
    second.kill.join
    release << true
    first.join

    idle = false
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.5
    until got || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      idle ||= @pool.stat[:idle] == 1
      sleep 0.01
    end

    assert got, idle ? "a connection sat in the queue while two threads waited for one" : "the disconnect never reaped the dead thread's connection"
  ensure
    disconnecter&.join(5)
    waiter&.join(5)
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
