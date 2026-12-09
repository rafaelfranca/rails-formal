# frozen_string_literal: true

# Replays on the real pool the trace TLC finds for NoStrandedWaiter with
# connects that raise (before_60268.cfg). Copy into activerecord/test/cases/
# of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/failed_connect_test.rb
#
# The assertions describe the fixed behaviour. The stranded checkout was fixed
# by https://github.com/rails/rails/pull/60268: the test fails on its parent
# commit (11778b78a63, the first parent of its merge 992a6c1165e).
require "cases/helper"

class FailedConnectTest < ActiveRecord::TestCase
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

  # Two threads are each establishing a connection, so a third finds the pool
  # full and waits. Both connects raise. Before the fix the pool was then empty
  # and had room, nothing woke the third thread, and it raised
  # ConnectionTimeoutError after checkout_timeout.
  test "a checkout that waits behind two connects that fail establishes its own connection" do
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
      begin
        result = @pool.checkout
      rescue ActiveRecord::ConnectionTimeoutError => error
        result = error
      end
      [result, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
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

    assert waiter.join(5), "the third checkout did not end"
    connection, waited = waiter.value
    assert_kind_of ActiveRecord::ConnectionAdapters::AbstractAdapter, connection
    assert_operator waited, :<, 2, "the third checkout waited for its timeout"
    assert_equal 1, @pool.stat[:connections]
  ensure
    fail_now&.close
    connecters&.each { |thread| thread.kill.join(5) }
    waiter&.kill&.join(5)
  end
end
