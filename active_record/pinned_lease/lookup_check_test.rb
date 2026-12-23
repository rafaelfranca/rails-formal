# frozen_string_literal: true

# The traces TLC finds with the connection_lease of rails/rails#60924 (open),
# on the real pool: lookup_check_expire.cfg, lookup_check_query.cfg,
# lookup_check_next_pin.cfg and lookup_check_crossing.cfg, and one the model
# does not have, ActiveRecord::Base.connection. Copy into activerecord/test/cases/ of a checkout
# of the pull request and run:
#
#   cd activerecord && bin/test test/cases/lookup_check_test.rb
#
# The pull request clears a lease on a connection that is neither the thread's
# own nor pinned, when the thread looks its lease up. It reads `owner` and
# `pinned` without a lock, so the tests stop the borrowing thread right after
# its read of `pinned` and let the test thread unpin there.
#
# The assertions describe the hazard, so the tests pass while it exists. All
# but "a lease kept across an unpin" are skipped on a Rails without the check.
require "cases/helper"

class LookupCheckTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    @pool = ActiveRecord::Base.connection_pool
    @pool.release_connection
    @pool.pin_connection!(true)
    @pinned = @pool.lease_connection
    @events = Queue.new
    @resume = Queue.new
  end

  teardown do
    @pool.disconnect!
  end

  test "a release whose check passed still checks in a connection that was unpinned" do
    error = nil
    borrower = borrower do
      @pool.release_connection
    rescue ActiveRecord::ActiveRecordError => e
      error = e
    end

    unpin_after_the_check
    @resume << true
    borrower.join

    assert_equal "Cannot expire connection, it is not currently leased.", error&.message
  end

  test "a lease whose check passed is of a connection another thread has checked out" do
    leased = owner = result = nil
    borrower = borrower do
      leased = @pool.lease_connection
      owner = leased.owner
      result = leased.select_value("SELECT 1")
    end

    unpin_after_the_check
    checked_out = @pool.checkout
    @resume << true
    borrower.join

    assert_same @pinned, checked_out, "the test thread checked the unpinned connection out"
    assert_same @pinned, leased, "and the borrowing thread still got it from its lease"
    assert_same Thread.current, owner
    assert_equal 1, result, "and ran a query on it"
  ensure
    @pool.checkin(checked_out) if checked_out
  end

  test "Base.connection returns nil when the unpin runs between its two lookups" do
    connection = :unset
    borrower = borrower do
      # permanent_lease? looks the lease up, then active_connection does
      connection = ActiveRecord::Base.connection
    end

    unpin_after_the_check
    @resume << true
    borrower.join

    assert_nil connection
  end

  test "a thread whose stale lease was cleared checks out the connection of the next pin" do
    leased = Queue.new
    kept = again = nil
    borrower = Thread.new do
      @pool.lease_connection
      leased << true
      @resume.pop
      kept = @pool.active_connection?
      again = @pool.lease_connection
      again.select_value("SELECT 1")
    end

    leased.pop
    @pool.unpin_connection! # the end of one test
    held = @pool.checkout # the first connection is in use elsewhere
    @pool.pin_connection!(true) # the beginning of the next, on another connection
    next_pinned = @pool.lease_connection
    next_pinned.begin_transaction(joinable: false)
    assert_not_same @pinned, next_pinned
    assert_not_predicate next_pinned.current_transaction, :materialized?
    @resume << true
    borrower.join

    skip "this Rails does not check the lease when it is looked up" if kept
    assert_same next_pinned, again, "the unit of work of the first test has the connection of the next"
    assert_predicate next_pinned.current_transaction, :materialized?, "and its query began the transaction"
  ensure
    next_pinned.rollback_transaction if next_pinned&.transaction_open?
    @pool.unpin_connection!
    @pool.checkin(held) if held
  end

  test "a lease kept across an unpin joins the transaction of the next pin" do
    leased = Queue.new
    kept = again = nil
    borrower = Thread.new do
      @pool.lease_connection
      leased << true
      @resume.pop
      kept = @pool.active_connection?
      again = @pool.lease_connection
      again.select_value("SELECT 1")
    end

    leased.pop
    @pool.unpin_connection! # the end of one test
    @pool.pin_connection!(true) # the beginning of the next
    assert_same @pinned, @pool.lease_connection, "the next pin is of the same connection"
    @pinned.begin_transaction(joinable: false)
    assert_not_predicate @pinned.current_transaction, :materialized?
    @resume << true
    borrower.join

    assert_same @pinned, kept, "the borrowing thread kept its lease"
    assert_same @pinned, again
    assert_predicate @pinned.current_transaction, :materialized?, "and its query began the transaction of the next pin"
  ensure
    @pinned.rollback_transaction if @pinned.transaction_open?
    @pool.unpin_connection!
  end

  private
    # A thread that borrows the pinned connection and then runs the block,
    # stopping after the first read of `pinned` it makes in there.
    def borrower(&block)
      leased = Queue.new
      thread = Thread.new do
        @pool.lease_connection
        events, resume, armed, me = @events, @resume, true, Thread.current
        @pinned.define_singleton_method(:pinned) do
          value = super()
          if armed && Thread.current.equal?(me)
            armed = false
            events << :checked
            resume.pop
          end
          value
        end
        leased << true
        block.call
      ensure
        @events << :done
      end
      leased.pop
      thread
    end

    def unpin_after_the_check
      if @events.pop == :done
        @pool.unpin_connection!
        skip "this Rails does not check the lease when it is looked up"
      end
      @pool.unpin_connection!
    end
end
