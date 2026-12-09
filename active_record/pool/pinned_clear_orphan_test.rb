# frozen_string_literal: true

# Replays on the real pool the trace TLC finds for AvailIsIdle
# (before_60258.cfg). Copy into activerecord/test/cases/ of a
# rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/pinned_clear_orphan_test.rb
#
# Fixed by https://github.com/rails/rails/pull/60258. The assertions describe
# the fixed behaviour, so the test fails on that pull request's parent commit
# (4d209c3ac58, the first parent of its merge 920674ca58c).
require "cases/helper"

class PinnedClearOrphanTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  # clear_reloadable_connections drops a connection that requires reloading
  # from @connections (every SQLite connection does). Before #60258 it dropped
  # the pinned one too, and without a checkout to put it back, unpin checked
  # it in: it was in the queue and not in the pool, which then handed it out
  # and had room for one more than its maximum. Now the pinned connection
  # stays in the pool.
  test "clear_reloadable_connections then unpin keeps the pinned connection in the pool" do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 1, checkout_timeout: 0.2, reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)

    pinned = pool.lease_connection
    pinned.define_singleton_method(:requires_reloading?) { true }
    pool.pin_connection!(true)

    pool.clear_reloadable_connections
    pool.unpin_connection!

    assert_equal 1, pool.stat[:connections]
    assert_equal 1, pool.num_available_in_queue

    # The pool of 1 hands it out, and has no room for another.
    checked_out = pool.checkout
    assert_same pinned, checked_out
    assert_includes pool.connections, checked_out
    assert_raises(ActiveRecord::ConnectionTimeoutError) { pool.checkout }
    assert_equal 1, pool.max_connections
  ensure
    pool&.disconnect!
  end
end
