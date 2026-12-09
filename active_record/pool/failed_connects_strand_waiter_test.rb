# frozen_string_literal: true

# Reproduces on the real pool the trace TLC finds for NoStrandedWaiter with
# connects that raise (faults_strand_waiter.cfg). Copy into
# activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/failed_connects_strand_waiter_test.rb
#
# The assertions describe the hazard, so the test passes while it exists
# (rails/rails 11bc6181af5). https://github.com/rails/rails/pull/60268
# proposes a fix; with it the test fails.
require "cases/helper"

class FailedConnectsStrandWaiterTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 2, checkout_timeout: 0.5, reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    @pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)
  end

  teardown { @pool.disconnect! }

  # Two threads are each establishing a connection, so a third finds the pool
  # full and waits. Both connects raise: the pool is empty, has room, and
  # nothing wakes the third thread.
  test "a checkout that waits behind two connects that fail waits for its timeout on an empty pool" do
    connecting = Queue.new
    fail_now = Queue.new
    @pool.define_singleton_method(:new_connection) do
      connecting << true
      fail_now.pop(timeout: 5)
      raise ActiveRecord::ConnectionNotEstablished, "the database is down"
    end

    connecters = 2.times.map do
      Thread.new do
        @pool.checkout
      rescue ActiveRecord::ConnectionNotEstablished => error
        error
      end
    end
    2.times { assert connecting.pop(timeout: 5), "a connect did not start" }

    waiter = Thread.new do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @pool.checkout
    rescue ActiveRecord::ConnectionTimeoutError => error
      [error, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
    end
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until @pool.num_waiting_in_queue == 1
      flunk "the third checkout did not wait" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      Thread.pass
    end

    # from here the third thread could connect: the pool is empty and has room
    @pool.singleton_class.send(:remove_method, :new_connection)
    2.times { fail_now << true }
    connecters.each do |thread|
      assert thread.join(5), "a connect did not end"
      assert_kind_of ActiveRecord::ConnectionNotEstablished, thread.value
    end
    assert_equal 0, @pool.stat[:connections]

    assert waiter.join(5), "the third checkout did not end"
    error, waited = waiter.value
    assert_kind_of ActiveRecord::ConnectionTimeoutError, error
    assert_operator waited, :>=, 0.5
    assert_equal 0, @pool.stat[:connections]
  ensure
    fail_now&.close
    connecters&.each { |thread| thread.kill.join(5) }
    waiter&.kill&.join(5)
  end
end
