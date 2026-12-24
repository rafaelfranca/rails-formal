# frozen_string_literal: true

# Replays before_60924.cfg on the real pool: a lookup after unpin must drop the stale lease.
# Copy into activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/unpin_in_flight_test.rb
#
# Passes with rails/rails#60924 and fails on the first parent of its merge.
require "cases/helper"

class UnpinInFlightTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  test "a unit of work that looks up its lease after unpin drops the borrowed connection" do
    executor = Class.new(ActiveSupport::Executor)
    ActiveRecord::ConnectionAdapters::ConnectionPool.install_executor_hooks(executor)
    pool = ActiveRecord::Base.connection_pool
    pool.release_connection

    pool.pin_connection!(true)
    pinned = pool.lease_connection

    leased = Queue.new
    resume = Queue.new
    active = other = error = nil

    server = Thread.new do
      executor.wrap do
        assert_same pinned, ActiveRecord::Base.lease_connection
        leased << true
        resume.pop
        active = pool.active_connection?
        other = Thread.new { pool.checkout.tap { |c| pool.checkin(c) } }.value
      end
    rescue ActiveRecord::ActiveRecordError => e
      error = e
    end

    leased.pop
    pool.unpin_connection! # what teardown_transactional_fixtures does
    resume << true
    server.join

    assert_nil active, "the borrowing thread's lookup drops the unpinned connection"
    assert_same pinned, other, "another thread can check the unpinned connection out"
    assert_nil error, "executor completion does not check the unpinned connection back in"
  ensure
    pool&.disconnect!
  end
end
