# frozen_string_literal: true

# Replays on the real pool the trace TLC finds for NoLockCycle
# (before_58490.cfg), the deadlock of
# https://github.com/rails/rails/issues/58478. Copy into
# activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/repin_deadlock_test.rb
#
# The assertions describe the fixed behaviour. The deadlock was fixed by
# https://github.com/rails/rails/pull/58490: the test fails on its parent
# commit (5a046ace6cf, the first parent of its merge 49ed62d584f) after its
# timeout.
require "cases/helper"

class RepinDeadlockTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 3, checkout_timeout: 1, reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    @pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)
    @threads = []
  end

  teardown do
    @threads.each(&:kill).each { |thread| thread.join(1) }
    @pool.unpin_connection! if @pool.instance_variable_get(:@pinned_connection)
    @pool.disconnect!
  end

  # As between two transactional tests while another thread (an Action Cable
  # worker) checks out: the checkout reads the pinned connection's lock, the
  # pin ends and a new connection is pinned with a lock of its own. The
  # checkout takes the old lock, then the pool's monitor, finds a connection
  # pinned and verifies it, which takes the new pin's lock. A thread that
  # checks out the new pinned connection takes that lock first and waits for
  # the monitor. Before #58490 both waited forever. Now the first thread
  # releases both locks and checks out again.
  test "a checkout across an unpin and a pin of another connection does not deadlock" do
    checkout_across_repin(same_connection: false)
  end

  # The same when the same connection is pinned again: the new pin installs a
  # new lock, so the connection is the same and its lock is not.
  test "a checkout across an unpin and a new pin of the same connection does not deadlock" do
    checkout_across_repin(same_connection: true)
  end

  private
    def checkout_across_repin(same_connection:)
      @pool.pin_connection!(true)
      old = @pool.instance_variable_get(:@pinned_connection)

      read = Queue.new
      go = Queue.new
      # Pause the reader once, right after it read the lock of the first pin.
      old.define_singleton_method(:lock) do
        lock = super()
        if Thread.current[:pause_after_reading_lock]
          Thread.current[:pause_after_reading_lock] = false
          read << true
          go.pop
        end
        lock
      end

      reader = new_thread do
        Thread.current[:pause_after_reading_lock] = true
        @pool.checkout
      end
      assert read.pop(timeout: 1)

      @pool.unpin_connection!
      # Keep the old connection checked out, so the next pin takes another.
      assert_same old, @pool.checkout unless same_connection
      @pool.pin_connection!(true)
      pinned = @pool.instance_variable_get(:@pinned_connection)
      assert_equal same_connection, old.equal?(pinned)
      assert_not_predicate pinned, :connected?, "a connection that never connected connects in verify!, inside its lock"

      # Once the reader verifies the new pinned connection, with the monitor,
      # another thread checks it out. The verification goes on once that thread
      # waits.
      second = nil
      verifying = Queue.new
      pinned.define_singleton_method(:verify) do
        if Thread.current.equal?(reader) && verifying.empty?
          verifying << true
          Thread.pass until second&.stop?
        end
        super()
      end

      go << true
      assert verifying.pop(timeout: 1)
      second = new_thread { @pool.checkout }
      assert reader.join(2), "deadlock: the reader holds the old pin's lock and the monitor, and waits for the new pin's lock"
      assert second.join(2), "the second checkout did not end"
      assert_same pinned, reader.value
      assert_same pinned, second.value
    end

    def new_thread(&block)
      Thread.new(&block).tap { |thread| @threads << thread }
    end
end
