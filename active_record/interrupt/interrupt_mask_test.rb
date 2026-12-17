# frozen_string_literal: true

# Copy with postgresql_helper.rb into activerecord/test/cases/, then:
#   PGDATABASE=activerecord_unittest bin/test test/cases/interrupt_mask_test.rb
# The throw-away tests replay #60644 and #60654. The outer-mask tests replay
# #60674: they pass on ca1c06298ac and fail on 3b1392186d0; the unmasked tests
# pass on both.
require_relative "postgresql_helper"
require "active_support/connection_pool"

class InterruptMaskTest < ActiveRecord::TestCase
  include InterruptedQueryHelper
  self.use_transactional_tests = false

  def test_throw_away_with_the_owner_check
    assert_disconnect
  end

  def test_throw_away_with_the_thread_monitor
    assert_disconnect(thread_monitor: true)
  end

  def test_reconnect_with_an_outer_mask
    connection = new_pool.checkout
    connection.define_singleton_method(:reconnect) do
      target = Thread.current
      Thread.new { target.raise(Interrupted) }.join
      super()
    end
    manager = connection.transaction_manager
    assert_mask_preserved { connection.reconnect!(restore_transactions: true) }
    assert_same manager, connection.transaction_manager
    assert_not connection.instance_variable_get(:@needs_reconnect)
  end

  def test_interrupted_reconnect_puts_the_transactions_back
    connection = new_pool.checkout
    manager = connection.transaction_manager
    configured = false
    connection.define_singleton_method(:configure_connection) do
      target = Thread.current
      Thread.new { target.raise(Interrupted) }.join
      configured = true
    end

    assert_raises(Interrupted) { connection.reconnect!(restore_transactions: true) }
    assert_not configured, "configure_connection was not interrupted"
    assert_same manager, connection.transaction_manager
    assert connection.instance_variable_get(:@needs_reconnect)
  end

  def test_cache_pool_with_an_outer_mask
    pool = ActiveSupport::ConnectionPool.new(size: 1) { Object.new }
    assert_mask_preserved do
      pool.with do
        target = Thread.current
        Thread.new { target.raise(Interrupted) }.join
      end
    end
    assert_equal 1, pool.idle
  end

  def test_unmasked_cache_call_is_interrupted_before_it_returns
    pool = ActiveSupport::ConnectionPool.new(size: 1) { Object.new }
    started = Queue.new
    release = Queue.new
    worker = Thread.new do
      pool.with do
        started << true
        release.pop # a slow cache call
      end
    rescue Interrupted
      :interrupted
    end

    assert started.pop(timeout: 5)
    worker.raise(Interrupted)
    assert worker.join(5), "interrupt waited for the cache call to return"
    assert_equal :interrupted, worker.value
    assert_equal 1, pool.idle
  ensure
    release << true
    worker&.join
  end

  private
    def assert_disconnect(thread_monitor: false)
      pool = new_pool
      connection = pool.checkout
      connection.lock_thread = Thread.current if thread_monitor
      connection.connect!
      assert_predicate connection, :connected?
      pool.define_singleton_method(:remove) do |conn|
        super(conn)
        target = Thread.current
        Thread.new { target.raise(Interrupted) }.join
      end

      assert_raises(Interrupted) { connection.throw_away! }
      assert_not_includes pool.connections, connection
      assert_not_predicate connection, :connected?
      wait_until("the removed connection still has a backend") { backends.empty? }
    ensure
      connection&.disconnect!
    end

    def assert_mask_preserved
      returned = false
      assert_raises(Interrupted) do
        Thread.handle_interrupt(Object => :never) do
          yield
          returned = true
        end
      end
      assert returned, "interrupted before leaving the caller's mask"
    end
end
