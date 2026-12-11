# frozen_string_literal: true

# Replays on the real pool the trace TLC finds for MaintainingCounts with
# before_60256.cfg. Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/maintenance_leak_test.rb
#
# Fixed by https://github.com/rails/rails/pull/60256. The assertions describe
# the fixed behaviour, so the test fails on that pull request's parent commit
# (0ef62b41054, the first parent of its merge 64cfee5f628).
require "cases/helper"

class MaintenanceLeakTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  # The pool runs maintenance on its async executor when it has one, as the
  # reaper does in an application. test/support/connection.rb of Active Record
  # configures the global one; a stand-in for cases/helper does not, and then
  # keep_alive would run the stuck ping on the test's own thread.
  setup do
    @async_query_executor = ActiveRecord.async_query_executor
    ActiveRecord.async_query_executor = :global_thread_pool

    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 2, checkout_timeout: 0.2, reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    @pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)
  end

  teardown do
    @pool.disconnect!
    ActiveRecord.async_query_executor = @async_query_executor
  end

  # A keepalive ping is stuck, as on a database that stopped answering.
  # disconnect! gives up waiting for that connection and takes it. When the
  # ping returns, return_from_maintenance raises in conn.expire. Before #60256
  # that skipped counting @maintaining down, and from then on a checkout that
  # found the queue empty waited for a connection "under maintenance" that did
  # not exist. Now @maintaining is counted down in an ensure.
  test "disconnect! during maintenance leaves no connection counted as under maintenance" do
    assert @pool.async_executor, "the pool has an async executor"

    conn = @pool.checkout
    @pool.checkin(conn)

    pinging = Queue.new
    resume = Queue.new
    conn.define_singleton_method(:active?) do
      pinging << true
      resume.pop(timeout: 5)
      true
    end

    # return_from_maintenance calls conn.expire(false)
    expired = Queue.new
    conn.define_singleton_method(:expire) do |*args|
      super(*args)
    rescue => error
      expired << error
      raise
    end

    @pool.keep_alive(-1) # on the pool's executor, as the reaper runs it
    assert pinging.pop(timeout: 5), "the keepalive ping did not start"

    @pool.disconnect!
    resume << true
    assert_equal "Cannot expire connection, it is not currently leased.", expired.pop(timeout: 5)&.message

    assert_equal 0, @pool.instance_variable_get(:@maintaining), "no connection is under maintenance"
    assert_equal 0, @pool.stat[:connections], "the pool is empty"

    2.times do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      checked_out = assert_nothing_raised { @pool.checkout }
      waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      assert_operator waited, :<, 0.2
      assert_not_same conn, checked_out
      assert_includes @pool.connections, checked_out
    end
    assert_equal 2, @pool.stat[:connections], "the pool establishes new connections"
  ensure
    resume&.close
  end
end
