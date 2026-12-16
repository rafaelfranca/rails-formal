# frozen_string_literal: true

# Replays on the real pool the traces TLC finds for GroupWaits,
# CollectedBounded and NoLockCycle (before_60257.cfg, retired since
# rails-formal 527229f, before_60257_spins.cfg and before_60262.cfg). Copy
# into activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/pinned_disconnect_test.rb
#
# The assertions describe the fixed behaviour. GroupWaits and
# CollectedBounded were fixed by https://github.com/rails/rails/pull/60257:
# their tests fail on its parent commit (64cfee5f628, the first parent of its
# merge 0396268425c). NoLockCycle was fixed by
# https://github.com/rails/rails/pull/60262: its test fails on that pull
# request's parent commit (09ef05b6e9e, the first parent of its merge
# e9963dc86d3).
require "cases/helper"

class PinnedDisconnectTest < ActiveRecord::TestCase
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

  teardown do
    @pool.unpin_connection! if @pool.instance_variable_get(:@pinned_connection)
    @pool.disconnect!
  end

  test "disconnect waits for a connection another thread uses" do
    with_connection_held_by_another_thread do
      @pool.lease_connection

      assert_raises(ActiveRecord::ExclusiveConnectionTimeoutError) { @pool.disconnect }
    end
  end

  # With a pinned connection every checkout returns that connection. Before
  # #60257 attempt_to_checkout_all_existing_connections counted each one, and
  # had "all" the connections once it counted as many as the pool had: it took
  # the other thread's connection. Now it counts the pinned connection once and
  # bypasses it, so it waits for the other thread's, as without a pin.
  test "with a pinned connection, disconnect waits for a connection another thread uses" do
    with_connection_held_by_another_thread do |other|
      @pool.lease_connection
      @pool.pin_connection!(true)

      assert_raises(ActiveRecord::ExclusiveConnectionTimeoutError) { @pool.disconnect }

      assert_predicate other, :in_use?, "the other thread keeps its connection"
      assert_includes @pool.connections, other
    end
  end

  # When another thread is establishing a connection, the count went past the
  # number of connections and never equalled it again, and before #60257 the
  # pinned checkout never waited, so disconnect spun with no timeout. Now each
  # round waits for a connection, and disconnect times out.
  test "with a pinned connection, disconnect times out while another thread connects" do
    connecting = Queue.new
    resume = Queue.new
    @pool.lease_connection

    gate = true
    @pool.define_singleton_method(:new_connection) do
      if gate
        gate = false
        connecting << true
        resume.pop(timeout: 5)
      end
      super()
    end

    other = Thread.new { @pool.checkout }
    assert connecting.pop(timeout: 5), "the other thread did not start connecting"
    @pool.pin_connection!(true)

    # The rounds of disconnect's loop, each a checkout for exclusive access.
    rounds = 0
    disconnecter = nil
    @pool.define_singleton_method(:checkout_for_exclusive_access) do |*args|
      rounds += 1 if Thread.current.equal?(disconnecter)
      super(*args)
    end

    result = nil
    disconnecter = Thread.new do
      Thread.stop
      @pool.disconnect
      result = :disconnected
    rescue ActiveRecord::ExclusiveConnectionTimeoutError => error
      result = error.class
    end
    Thread.pass until disconnecter.stop?
    disconnecter.run
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    while disconnecter.alive?
      flunk "disconnect spins: #{rounds} rounds" if rounds > @pool.max_connections
      flunk "disconnect made #{rounds} rounds in 5 seconds" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      Thread.pass
    end
    resume << true
    assert other.join(5), "the other thread did not finish connecting"

    assert_equal ActiveRecord::ExclusiveConnectionTimeoutError, result
    assert_operator rounds, :<=, @pool.max_connections
    assert_predicate other.value, :in_use?
  ensure
    disconnecter&.kill&.join(5)
    resume << true
    other&.kill&.join(5)
  end

  # checkout takes the pinned connection's lock, then the pool's monitor.
  # Before #60262 disconnect disconnected the pinned connection, which takes
  # its lock, with the monitor held: the other order, and neither wait has a
  # timeout. Now it disconnects it after it lets go of the monitor.
  test "with a pinned connection, disconnect and a checkout in another thread do not deadlock" do
    @pool.lease_connection
    @pool.pin_connection!(true)
    pinned = @pool.lease_connection

    has_lock = Queue.new
    go = Queue.new
    borrower = Thread.new do
      pinned.lock.synchronize do # the first thing checkout does
        has_lock << true
        raise "the borrower was not let go" unless go.pop(timeout: 5)
        @pool.checkout
      end
    end
    assert has_lock.pop(timeout: 5), "the borrower did not take the lock"

    # The scheduler: disconnect gets the monitor first. It steals the pinned
    # connection under the monitor, before it disconnects it; the borrower
    # runs there, and waits for the monitor.
    disconnecter = nil
    stole = Queue.new
    pinned.define_singleton_method(:steal!) do
      if Thread.current.equal?(disconnecter) && stole.empty?
        stole << true
        go << true
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
        until go.empty? && borrower.status == "sleep"
          raise "the borrower did not wait for the monitor" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          Thread.pass
        end
      end
      super()
    end
    disconnecter = Thread.new { Thread.stop; @pool.disconnect }
    Thread.pass until disconnecter.stop?
    disconnecter.run

    assert disconnecter.join(1), "disconnect is still waiting, 5 times its timeout later"
    assert borrower.join(1), "and so is the checkout"
    assert_not_predicate stole, :empty?, "disconnect did not steal the pinned connection"
    assert_same pinned, borrower.value
  ensure
    disconnecter&.kill&.join(5)
    borrower&.kill&.join(5)
  end

  private
    def with_connection_held_by_another_thread
      ready = Queue.new
      release = Queue.new
      holder = Thread.new do
        ready << @pool.checkout
        release.pop(timeout: 5)
      end
      yield ready.pop(timeout: 5)
    ensure
      release << true
      holder&.kill&.join(5)
    end
end
