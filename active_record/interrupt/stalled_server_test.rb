# frozen_string_literal: true

# A server that stops answering new connections, as behind a blackholed
# route (rails/rails#58990): the postmaster of a PostgreSQL server of its own
# is stopped with SIGSTOP, so its backends go on and nothing accepts a
# connection or a cancel request. Needs libpq's environment (PGDATABASE,
# PGHOST, PGUSER) to name a server this process may signal, and that nothing
# else uses: every client of it waits meanwhile. Copy with
# postgresql_helper.rb into activerecord/test/cases/ and run there:
#
#   PGDATABASE=activerecord_unittest bin/test test/cases/stalled_server_test.rb
#
# The first is the replay of rails/rails#59172: it fails on the first parent
# of its merge (aad9b0aff4c7) and passes on the merge (bf7957a6acc4).
# The second passes on both. It fails once disconnect! sends a cancel
# request before it closes the socket, also with the one bounded at one
# second that rails/rails#60105 had at 6ad658931228: the test allows less.
require_relative "postgresql_helper"

class StalledServerTest < ActiveRecord::TestCase
  include InterruptedQueryHelper
  self.use_transactional_tests = false

  def setup
    super
    @postmaster = File.read(File.join(@admin.exec("SHOW data_directory").getvalue(0, 0), "postmaster.pid")).to_i
  end

  def teardown
    Process.kill("CONT", @postmaster)
    @stuck&.each { |thread| thread.join(5) }
    super
  end

  # NoCheckoutBehindStall
  def test_a_checkout_does_not_wait_for_a_preconnect_that_the_server_does_not_answer
    pool = new_pool(max_connections: 2, checkout_timeout: 1)
    pool.with_connection { |connection| connection.select_value("SELECT 1") }
    pool.retire_old_connections(0)
    Process.kill("STOP", @postmaster)

    @stuck = [Thread.new { pool.preconnect }]
    wait_until("preconnect never started") { pool.stat[:busy] == 1 }

    # the pool has one connection and room for another, which a checkout
    # gets without a round trip: it connects at its first query
    connection = nil
    begin
      connection = pool.checkout
    rescue ActiveRecord::ConnectionTimeoutError
    end
    assert connection, "the checkout waited for the connection under maintenance, and timed out"
  ensure
    pool.checkin(connection) if connection
  end

  # DisconnectNeverWaits: ConnectionPool#disconnect calls disconnect! on
  # each connection inside the pool's monitor
  def test_disconnect_does_not_wait_for_a_cancel_that_the_server_does_not_answer
    pool = new_pool
    abandon_query(pool, seconds: 3)
    Process.kill("STOP", @postmaster)

    @stuck = [Thread.new { pool.disconnect! }]
    @stuck.first.join(1)

    assert_not @stuck.first.alive?, "disconnect! waits for the cancel request, inside the pool's monitor"
  end
end
