# frozen_string_literal: true

# Reproduces on the real pool the traces TLC finds for NoLockCycle,
# NoPoolError and PinnedDisconnectIsPinned (late_unpin_deadlock.cfg,
# late_unpin_raises.cfg and late_unpin_disconnect.cfg), which all start as
# the one for GroupWaits (late_unpin.cfg). Copy into
# activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/late_unpin_test.rb
#
# The assertions describe what happens today, so the tests pass while the
# hazard exists.
#
# unpin_connection! changes @pinned_connection outside the pool's monitor and
# outside @reaper_lock, which a disconnect holds from its first look at the
# pool to the end of its block. A disconnect in another thread can therefore
# see a connection pinned when it counts the connections it has, and unpinned
# when it works on them or when it disconnects the one it saw pinned.
require "cases/helper"

class LateUnpinTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 2, checkout_timeout: 0.1, reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    @pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)
    @steps = Hash.new { |hash, key| hash[key] = Queue.new }
    @threads = []
  end

  teardown do
    @threads.each { |thread| thread.kill.join(5) }
  end

  # The pinned connection's lock is taken before the pool's monitor: checkout
  # and unpin_connection! do so. disconnect checks a connection in, which takes
  # the connection's lock, with the monitor held. It leaves the pinned
  # connection out, but here the connection stopped being the pinned one a
  # moment ago and still has the lock of its pin, which unpin_connection! is
  # inside.
  test "disconnect and unpin_connection! deadlock" do
    pinner = pinner_thread do
      reach(:pinned)
      wait_for(:unpin)
      @pool.unpin_connection!
    end
    connection = wait_for(:leased)

    # unpin_connection!: @pinned_connection = nil, then steal!, then
    # lock_thread = nil, then checkin
    connection.define_singleton_method(:steal!) do
      if Thread.current.equal?(pinner)
        test.reach(:unpinning)
        test.wait_for(:finish_unpin)
      end
      super()
    end
    disconnecter = disconnecter_thread

    wait_for(:disconnect_started)
    go(:pin)
    wait_for(:pinned)
    go(:collect)
    wait_for(:collected)
    go(:unpin)
    wait_for(:unpinning)
    go(:work)
    wait_until("disconnect waits for the connection's lock") { @steps[:work].empty? && disconnecter.status == "sleep" }
    go(:finish_unpin)

    assert_nil disconnecter.join(1), "disconnect returned"
    assert_nil pinner.join(1), "unpin_connection! returned"
    assert_match(/in `?.*checkin'/, disconnecter.backtrace.join("\n"))
    assert_match(/in `?.*checkin'/, pinner.backtrace.join("\n"))
  end

  # When unpin_connection! has let go of the lock as well, disconnect takes
  # the connection and disconnects it, and the checkin of unpin_connection!
  # finds a connection that nobody has.
  test "unpin_connection! raises when a disconnect takes its connection" do
    pinner = pinner_thread do
      reach(:pinned)
      wait_for(:unpin)
      @pool.unpin_connection!
    end
    wait_for(:leased)

    @pool.define_singleton_method(:checkin) do |conn|
      if Thread.current.equal?(pinner)
        test.reach(:unpinning)
        test.wait_for(:finish_unpin)
      end
      super(conn)
    end
    disconnecter = disconnecter_thread

    wait_for(:disconnect_started)
    go(:pin)
    wait_for(:pinned)
    go(:collect)
    wait_for(:collected)
    go(:unpin)
    wait_for(:unpinning)
    go(:work)
    assert disconnecter.join(5), "disconnect did not return"
    assert_nil disconnecter.value
    go(:finish_unpin)

    assert pinner.join(5), "unpin_connection! did not return"
    assert_kind_of ActiveRecord::ActiveRecordError, pinner.value
    assert_match(/Cannot expire connection, it is not currently leased/, pinner.value.message)
  end

  # Since #60263 disconnect calls disconnect! on the pinned connection once it
  # has let go of @reaper_lock, on the connection it read under the monitor.
  # When the connection is unpinned in between, it is back in the pool with no
  # lock, and disconnect closes it under the thread that checked it out.
  test "disconnect closes the connection it saw pinned under a thread that checked it out since" do
    pinner = pinner_thread do
      reach(:pinned)
      wait_for(:unpin)
      @pool.unpin_connection!
    end
    connection = wait_for(:leased)

    disconnecter = nil
    test = self
    @pool.define_singleton_method(:disconnect_pinned_connection) do |conn|
      if Thread.current.equal?(disconnecter)
        test.reach(:locks_released)
        test.wait_for(:disconnect_pinned)
      end
      super(conn)
    end
    disconnecter = disconnecter_thread

    wait_for(:disconnect_started)
    go(:pin)
    wait_for(:pinned)
    go(:collect)
    wait_for(:collected)
    go(:work)
    wait_for(:locks_released)
    go(:unpin)
    assert pinner.join(5), "unpin_connection! did not return"
    assert_nil pinner.value, "unpin_connection! raised"
    assert_same connection, @pool.checkout
    connection.execute("SELECT 1")
    assert_predicate connection, :connected?

    go(:disconnect_pinned)
    assert disconnecter.join(5), "disconnect did not return"
    assert_nil disconnecter.value
    assert_same Thread.current, connection.owner
    assert_not_predicate connection, :connected?, "disconnect closed a connection this thread is using"
  end

  def reach(step, value = true)
    @steps[step] << value
  end
  alias_method :go, :reach

  def wait_for(step)
    @steps[step].pop(timeout: 5) || raise("#{step} was not reached")
  end

  private
    # Leases a connection, and pins it once the disconnect has started.
    def pinner_thread
      thread = Thread.new do
        reach(:leased, @pool.lease_connection)
        wait_for(:pin)
        @pool.pin_connection!(true)
        yield
        nil
      rescue ActiveRecord::ActiveRecordError => error
        error
      end
      @threads << thread
      thread
    end

    # Calls disconnect, and stops where the trace needs another thread to run:
    # before it counts the connections it has, and before it works on them.
    def disconnecter_thread
      test = self
      thread = nil
      @pool.define_singleton_method(:test) { test }
      @pool.connections.each { |conn| conn.define_singleton_method(:test) { test } }
      @pool.define_singleton_method(:reap) do
        if Thread.current.equal?(thread)
          test.reach(:disconnect_started)
          test.wait_for(:collect)
        end
        super()
      end
      @pool.define_singleton_method(:attempt_to_checkout_all_existing_connections) do |*args|
        super(*args)
        if Thread.current.equal?(thread)
          test.reach(:collected)
          test.wait_for(:work)
        end
      end
      thread = Thread.new do
        Thread.stop
        @pool.disconnect
        nil
      rescue ActiveRecord::ActiveRecordError => error
        error
      end
      Thread.pass until thread.stop?
      @threads << thread
      thread.run
      thread
    end

    def wait_until(message)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until yield
        flunk "#{message}: not within 5 seconds" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        Thread.pass
      end
    end
end
