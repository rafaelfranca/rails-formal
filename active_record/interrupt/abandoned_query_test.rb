# frozen_string_literal: true

# rails/rails#60066, and what rails/rails#60105 does about it, on a real
# PostgreSQL server (libpq's environment: PGDATABASE, PGHOST, PGUSER). Copy
# with postgresql_helper.rb into activerecord/test/cases/ and run there:
#
#   PGDATABASE=activerecord_unittest bin/test test/cases/abandoned_query_test.rb
#
# rails/rails#60105 merged as bd1d29a32690. On its first parent, 5431776e9964,
# the first three, the one of flush and the one of reap fail. On the merge,
# and on 599c887858bc, the one of flush, the one of the backends and the one of the abandoned
# UPDATE fail: they are open, and pass with a cancel before reset and close,
# as #60105 had it at 6ad658931228.
require_relative "postgresql_helper"

class AbandonedQueryTest < ActiveRecord::TestCase
  include InterruptedQueryHelper
  self.use_transactional_tests = false

  # NoWaitOutsideTx
  def test_the_next_query_does_not_wait_for_the_abandoned_one
    pool = new_pool
    abandon_query(pool)

    waited = elapsed { pool.with_connection { |connection| connection.select_value("SELECT 1") } }

    assert_operator waited, :<, 1, "the next query waited for the abandoned one"
  end

  # NoCheckoutBehindAbandoned
  def test_a_checkout_does_not_wait_for_the_preconnect_of_an_abandoned_query
    pool = new_pool(max_connections: 2, checkout_timeout: 1)
    abandon_query(pool)

    abandoned = pool.connections.first
    maintenance = Thread.new { pool.preconnect }
    # it holds the connection, or is done with it already
    wait_until("preconnect never started") { pool.stat[:busy] == 1 || abandoned.verified? }

    connection = nil
    waited = elapsed do
      connection = pool.checkout
    rescue ActiveRecord::ConnectionTimeoutError
    end
    assert connection, "a pool with room for another connection raised ConnectionTimeoutError"
    assert_operator waited, :<, 0.5
  ensure
    maintenance&.join
    pool.checkin(connection) if connection
  end

  # Not in the model: with a pinned connection, as in a system test, checkout
  # calls verify inside the pool's monitor, so the whole pool waits
  def test_a_pinned_checkout_does_not_hold_the_pool_while_it_waits_for_the_abandoned_query
    pool = new_pool
    pool.pin_connection!(true)
    interrupt_when_running("pg_sleep(3)") { pool.with_connection { |connection| connection.execute("SELECT pg_sleep(3)") } }

    checkout = Thread.new { pool.checkout }
    wait_until("the checkout never ran") { !checkout.alive? || checkout.status == "sleep" }
    waited = elapsed { pool.stat }

    assert_operator waited, :<, 1, "pool.stat waited for the pool's monitor, held by a checkout that waits for the abandoned query"
  ensure
    checkout&.join
    pool.unpin_connection!
  end

  # BackendsBounded and NoOrphan: a pool of one connection, three timeouts
  def test_the_server_has_no_more_backends_than_the_pool_has_connections
    pool = new_pool(max_connections: 1)

    3.times do
      abandon_query(pool, seconds: 4)
      pool.with_connection { |connection| connection.select_value("SELECT 1") }
    end

    assert_operator backends.size, :<=, 1, "the server still runs:\n#{backends("state = 'active'").map(&:last).join("\n")}"
  end

  # NoOrphan through disconnect!: flush drops an idle connection whose query
  # the server still runs
  def test_flush_does_not_leave_the_abandoned_query_running
    pool = new_pool
    abandon_query(pool, seconds: 4)

    pool.flush(0)

    assert_empty pool.connections
    sleep 0.2
    assert_empty backends("state = 'active'"), "the server still runs the query of a connection that was closed"
  end

  # OrphanNeverBlocks, and what the orphan does when nothing waits for it:
  # the statement the client gave up is the one that wins
  def test_an_abandoned_update_does_not_overwrite_a_later_one
    pool = new_pool(max_connections: 1)
    pool.with_connection { |connection| connection.execute("INSERT INTO rf_rows VALUES (1, 'row')") }

    interrupt_when_running("pg_sleep(2)") do
      pool.with_connection { |connection| connection.execute("UPDATE rf_rows SET note = 'abandoned' FROM pg_sleep(2) WHERE id = 1") }
    end
    pool.with_connection { |connection| connection.execute("UPDATE rf_rows SET note = 'later' WHERE id = 1") }
    wait_until("the abandoned statement never ended") { backends("state = 'active'").empty? }

    assert_equal "later", @admin.exec("SELECT note FROM rf_rows").getvalue(0, 0)
  end

  # NoLeakedSocket (FixD): the thread that ran the query was killed, and the
  # reaper takes its connection back
  def test_reap_closes_the_connection_of_a_dead_thread_that_was_running_a_query
    pool = new_pool
    thread = Thread.new { pool.checkout.execute("SELECT pg_sleep(3)") }
    wait_until("the query never started") { backends("state = 'active' AND query LIKE '%pg_sleep(3)%'").any? }
    thread.kill
    thread.join
    connection = pool.connections.first

    waited = elapsed { pool.reap }

    assert_operator waited, :<, 1, "reap waited for the abandoned query"
    assert pool.connections.include?(connection) || !connection.connected?,
      "reap removed the connection from the pool and left its socket open"
    wait_until("the server still runs the query of a connection nobody has") { backends("state = 'active'").empty? } unless pool.connections.include?(connection)
  end
end
