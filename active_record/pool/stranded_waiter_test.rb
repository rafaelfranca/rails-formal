# frozen_string_literal: true

# Replays on the real pool the two traces TLC finds for NoStrandedWaiter
# (before_60249.cfg and before_60249_flush.cfg). Copy into
# activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/stranded_waiter_test.rb
#
# Both were fixed by https://github.com/rails/rails/pull/60249. The
# assertions describe the fixed behaviour, so the tests fail on that pull
# request's parent commit (7875b586048, the first parent of its merge 0ef62b41054).
require "cases/helper"

class StrandedWaiterTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 2, checkout_timeout: 0.5)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    @pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)
  end

  teardown { @pool.disconnect! }

  # before_60249.cfg: a checkout finds new connections blocked by a
  # disconnect, and the disconnect finishes before that checkout starts to
  # wait, after it counted the waiting threads. Before #60249 nothing woke the
  # checkout, though the pool was empty. Now it decides whether to wait again,
  # under the monitor, and establishes a new connection.
  test "a checkout that races a disconnect gets a new connection" do
    pool = @pool
    release = Queue.new
    holder = Thread.new { @pool.with_connection { release.pop(timeout: 5) } }
    wait_until { @pool.stat[:busy] == 1 }

    # Blocks new connections, then waits for the holder's connection.
    disconnecter = Thread.new { @pool.disconnect }
    wait_until { @pool.num_waiting_in_queue == 1 }

    # The pool starts this event between deciding to wait and waiting: the
    # disconnect finishes there.
    stat = nil
    listener = Object.new
    listener.define_singleton_method(:start) do |_name, _id, _payload|
      release << true
      disconnecter.join(5)
      stat = pool.stat
    end
    listener.define_singleton_method(:finish) { |_name, _id, _payload| }
    subscriber = ActiveSupport::Notifications.subscribe("checkout_wait.active_record", listener)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    conn = assert_nothing_raised { @pool.checkout }
    waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_not_predicate disconnecter, :alive?, "the disconnect was over when the wait began"
    assert_equal 0, stat[:connections], "and the pool had no connection"
    assert_equal 0, stat[:waiting]
    assert_operator waited, :<, 0.5
    assert_predicate conn, :in_use?
    assert_includes @pool.connections, conn
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    @pool.checkin(conn) if conn
    release << true
    holder&.kill&.join(5)
    disconnecter&.kill&.join(5)
  end

  # before_60249_flush.cfg: a connection is checked in, which signals the
  # waiting thread, and is flushed before that thread runs. Before #60249,
  # #flush did not make up for the connection it took from a waiting thread,
  # unlike #remove. Now it establishes a new one for that thread.
  test "a waiting checkout whose connection is flushed gets a new connection" do
    first = @pool.checkout
    second = @pool.checkout

    waited = nil
    waiter = Thread.new do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      conn = @pool.checkout
      waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      conn
    end
    wait_until { @pool.num_waiting_in_queue == 1 }

    # The monitor stands for the scheduler running the flush before the waiter.
    @pool.synchronize do
      @pool.checkin(first)
      @pool.flush(0)
    end
    assert waiter.join(5), "the waiting checkout did not finish"
    got = waiter.value

    assert_not_same first, got, "the flushed connection is gone"
    assert_equal 2, @pool.stat[:connections], "the pool is back at its maximum of 2"
    assert_operator waited, :<, 0.5
  ensure
    waiter&.kill&.join(5)
    @pool.checkin(second) if second
  end

  private
    def wait_until
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until yield
        raise "timed out" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        Thread.pass
      end
    end
end
