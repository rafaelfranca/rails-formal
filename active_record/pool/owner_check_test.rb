# frozen_string_literal: true

# rails/rails#60621, merged as 0d690b5060c6, gives a connection that is not
# pinned with a lock a ConcurrentUseCheck for a lock: `synchronize` raises
# when the caller is not the connection's owner and the owner is inside.
#
# Two paths of the pool itself read `connection.lock` of a connection they
# saw pinned, and synchronize on it: #checkout, before its critical section,
# and #disconnect_pinned_connection, after the group action released both
# locks. When the connection was unpinned in between, the lock they read is
# the check, and when another thread has checked the connection out and is
# using it, the check raised in a thread that did nothing wrong
# (owner_check_checkout.cfg and owner_check_disconnect.cfg). The second
# commit of the pull request has both skip a lock that is a check.
#
# Copy into activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/owner_check_test.rb
#
# The tests assert that second commit: they pass on the merge, and fail on
# the first commit of the pull request alone, 654f756d5a9. They pass on the
# first parent of the merge too, bdc5ca54357d, where there is no check to
# raise: the hazard only ever existed inside the pull request.
require "cases/helper"

class OwnerCheckTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 2, checkout_timeout: 1, reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    @pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)
    @steps = Hash.new { |hash, key| hash[key] = Queue.new }
    @threads = []
  end

  teardown do
    @threads&.each { |thread| thread.kill.join(5) }
  end

  # checkout: `while (connection = @pinned_connection)`, then
  # `lock = connection.lock` and `lock.synchronize`. The unpin comes between
  # the two reads, and another thread checks the connection out and uses it.
  test "a checkout that read the pinned connection before its unpin does not raise while another thread uses it" do
    connection = @pool.lease_connection
    @pool.pin_connection!(true)

    test = self
    reader = nil
    connection.define_singleton_method(:lock) do
      if Thread.current.equal?(reader) && !test.paused
        test.paused = true
        test.reach(:read_pinned)
        test.wait_for(:read_lock)
      end
      super()
    end
    reader = thread { reach(:checked_out, @pool.checkout) }
    wait_for(:read_pinned)

    @pool.unpin_connection!
    user = thread do
      conn = @pool.checkout
      conn.lock.synchronize do
        reach(:using, conn)
        wait_for(:done)
      end
      @pool.checkin(conn)
    end
    assert_same connection, wait_for(:using)

    go(:read_lock)
    assert reader.join(5), "checkout did not return"
    assert_nil reader.value, "checkout raised"
    assert_not_same connection, wait_for(:checked_out)

    go(:done)
    assert user.join(5)
    assert_nil user.value
  end

  # clear_reloadable_connections calls disconnect_pinned_connection on the
  # connection its block saw pinned, after it released @reaper_lock and the
  # monitor. disconnect does too, and reports the error instead of raising.
  test "a group action does not raise when the connection it saw pinned is unpinned and in use" do
    connection = @pool.lease_connection
    connection.execute("SELECT 1")
    @pool.pin_connection!(true)

    test = self
    clearer = nil
    @pool.define_singleton_method(:disconnect_pinned_connection) do |conn|
      if Thread.current.equal?(clearer)
        test.reach(:locks_released)
        test.wait_for(:disconnect_pinned)
      end
      super(conn)
    end
    clearer = thread { @pool.clear_reloadable_connections }
    wait_for(:locks_released)

    @pool.unpin_connection!
    user = thread do
      conn = @pool.checkout
      conn.lock.synchronize do
        reach(:using, conn)
        wait_for(:done)
      end
      @pool.checkin(conn)
    end
    assert_same connection, wait_for(:using)

    go(:disconnect_pinned)
    assert clearer.join(5), "clear_reloadable_connections did not return"
    assert_nil clearer.value, "clear_reloadable_connections raised"
    assert_predicate connection, :connected?, "the connection in use was closed"

    go(:done)
    assert user.join(5)
    assert_nil user.value
  end

  attr_accessor :paused

  def reach(step, value = true)
    @steps[step] << value
  end
  alias_method :go, :reach

  def wait_for(step)
    @steps[step].pop(timeout: 5) || raise("#{step} was not reached")
  end

  private
    def thread
      thread = Thread.new do
        yield
        nil
      rescue ActiveRecord::ActiveRecordError => error
        error
      end
      @threads << thread
      thread
    end
end
