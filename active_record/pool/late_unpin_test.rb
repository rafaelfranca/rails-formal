# frozen_string_literal: true

# Replays on the real pool the traces of before_60612_deadlock.cfg,
# before_60612_raises.cfg and before_60612_disconnect.cfg, and those of a pin
# without a lock (before_60612_raises_lockless.cfg and
# before_60612_disconnect_lockless.cfg), which all start as before_60612.cfg.
# Copy into activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/late_unpin_test.rb
#
# The tests assert the fix, rails/rails#60612: they pass on its merge,
# 9b773e6a5f6a, and fail on its first parent, dc0ab3c4fb87.
#
# Before it, unpin_connection! changed @pinned_connection outside the pool's
# monitor and outside @reaper_lock, which a disconnect holds from its first
# look at the pool to the end of its block. A disconnect in another thread
# could see a connection pinned when it counted the connections it had, and
# unpinned when it worked on them or when it disconnected the one it saw
# pinned. Since #60612 unpin_connection! runs under the monitor, a group
# action keeps the monitor from its last look to the end of its block, and
# the connection it saw pinned is disconnected only while it still is.
#
# Each test pauses the two threads where the trace has them. Where the fix
# has unpin_connection! wait for the monitor instead, the test goes on once
# that thread sleeps.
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

  # The pinned connection's lock is taken before the pool's monitor. Before
  # the fix, disconnect checked in, with the monitor, a connection that had
  # stopped being the pinned one a moment ago and still had the lock of its
  # pin, which unpin_connection! was inside, waiting for the monitor.
  test "disconnect and unpin_connection! do not deadlock" do
    pinner = pinner_thread
    connection = wait_for(:leased)
    pause_in(connection, :steal!, pinner)
    disconnecter = disconnecter_thread

    unpin_between_the_count_and_the_block(pinner)
    go(:work)
    wait_until("disconnect waits for the connection's lock") { @steps[:work].empty? && disconnecter.status == "sleep" }
    go(:finish_unpin)

    assert disconnecter.join(1), "disconnect deadlocked with unpin_connection!"
    assert pinner.join(1), "unpin_connection! deadlocked with disconnect"
    assert_nil disconnecter.value
    assert_nil pinner.value
  end

  # One step further, unpin_connection! had let go of the lock as well:
  # disconnect took the connection and disconnected it, and the checkin of
  # unpin_connection! found a connection that nobody had.
  test "unpin_connection! does not raise when a disconnect runs during it" do
    pinner = pinner_thread
    wait_for(:leased)
    pause_in(@pool, :checkin, pinner)
    disconnecter = disconnecter_thread

    unpin_between_the_count_and_the_block(pinner)
    go(:work)
    disconnecter.join(1)
    go(:finish_unpin)

    assert disconnecter.join(5), "disconnect did not return"
    assert_nil disconnecter.value
    assert pinner.join(5), "unpin_connection! did not return"
    assert_nil pinner.value, "unpin_connection! raised"
  end

  # Since #60263 disconnect calls disconnect! on the pinned connection once it
  # has let go of @reaper_lock, on the connection it read under the monitor.
  # When the connection is unpinned in between, it is back in the pool for
  # another thread to check out, and is left alone.
  test "disconnect does not close the connection it saw pinned once another thread checked it out" do
    pinner = pinner_thread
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
    assert_predicate connection, :connected?, "disconnect closed a connection this thread is using"
  end

  # A pin without a lock, pin_connection!(false), is what lock_threads = false
  # gives a test, as parallelize(with: :threads) sets it: the connection keeps
  # its NullLock. Nobody waits for it, so before the fix the two threads did
  # not deadlock: the disconnect took the connection in the middle of
  # unpin_connection!, whose steal! raised.
  test "without a lock, unpin_connection! does not raise when a disconnect runs during it" do
    pinner = pinner_thread(false)
    connection = wait_for(:leased)
    pause_in(connection, :steal!, pinner)
    disconnecter = disconnecter_thread

    unpin_between_the_count_and_the_block(pinner)
    assert_same ActiveSupport::Concurrency::NullLock, connection.lock
    go(:work)
    disconnecter.join(1)
    go(:finish_unpin)

    assert disconnecter.join(5), "disconnect did not return"
    assert_nil disconnecter.value
    assert pinner.join(5), "unpin_connection! did not return"
    assert_nil pinner.value, "unpin_connection! raised"
  end

  # Without a lock nothing but the monitor keeps unpin_connection! out of
  # disconnect_pinned_connection. Before the fix the unpin could come when
  # the disconnect was about to call disconnect!, and another thread could
  # check the connection out before it was closed.
  test "without a lock, unpin_connection! waits for the disconnect! of the pinned connection" do
    pinner = pinner_thread(false)
    connection = wait_for(:leased)

    disconnecter = nil
    test = self
    connection.define_singleton_method(:disconnect!) do
      if Thread.current.equal?(disconnecter)
        test.reach(:disconnecting)
        test.wait_for(:disconnect)
      end
      super()
    end
    disconnecter = disconnecter_thread

    wait_for(:disconnect_started)
    go(:pin)
    wait_for(:pinned)
    go(:collect)
    wait_for(:collected)
    go(:work)
    wait_for(:disconnecting)
    go(:unpin)
    assert_nil pinner.join(1), "unpin_connection! did not wait for the disconnect! of the pinned connection"

    go(:disconnect)
    assert disconnecter.join(5), "disconnect did not return"
    assert_nil disconnecter.value
    assert pinner.join(5), "unpin_connection! did not return"
    assert_nil pinner.value, "unpin_connection! raised"
  end

  def reach(step, value = true)
    @steps[step] << value
  end
  alias_method :go, :reach

  def wait_for(step)
    @steps[step].pop(timeout: 5) || raise("#{step} was not reached")
  end

  private
    # Leases a connection, pins it once the disconnect has started, and
    # unpins it when told.
    def pinner_thread(lock_thread = true)
      thread = Thread.new do
        reach(:leased, @pool.lease_connection)
        wait_for(:pin)
        @pool.pin_connection!(lock_thread)
        reach(:pinned)
        wait_for(:unpin)
        reach(:unpin_called)
        @pool.unpin_connection!
        nil
      rescue ActiveRecord::ActiveRecordError => error
        error
      end
      @threads << thread
      thread
    end

    # Pauses thread inside receiver.name, until finish_unpin.
    def pause_in(receiver, name, thread)
      test = self
      receiver.define_singleton_method(name) do |*args|
        if Thread.current.equal?(thread)
          test.reach(:unpinning)
          test.wait_for(:finish_unpin)
        end
        super(*args)
      end
    end

    # The disconnect has counted the pinned connection among those it has,
    # and has not started its block. The unpin then runs up to its pause, or,
    # since the fix, waits for the monitor.
    def unpin_between_the_count_and_the_block(pinner)
      wait_for(:disconnect_started)
      go(:pin)
      wait_for(:pinned)
      go(:collect)
      wait_for(:collected)
      go(:unpin)
      wait_for(:unpin_called)
      wait_until("unpin_connection! pauses or waits") { pinner.status == "sleep" }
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
