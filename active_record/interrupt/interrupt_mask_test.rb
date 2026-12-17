# frozen_string_literal: true

# Copy with postgresql_helper.rb into activerecord/test/cases/, then:
#   PGDATABASE=activerecord_unittest bin/test test/cases/interrupt_mask_test.rb
# The first two assert #60644 and #60654 respectively. The last two assert
# what should hold for an application's :never, and fail on cdd145228daa.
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
    assert_mask_preserved { connection.reconnect!(restore_transactions: true) }
  end

  def test_cache_pool_with_an_outer_mask
    pool = ActiveSupport::ConnectionPool.new(size: 1) { Object.new }
    assert_mask_preserved do
      pool.with do
        target = Thread.current
        Thread.new { target.raise(Interrupted) }.join
      end
    end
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
