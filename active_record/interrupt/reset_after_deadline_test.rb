# frozen_string_literal: true

# A sequence on one thread, not a finding of the model. Run by itself:
#   PGDATABASE=activerecord_unittest .ultimate/ruby/run <sha> <this file>
# or copy it to activerecord/test/cases/ and run it on each adapter:
#   ARCONN=postgresql bin/test test/cases/reset_after_deadline_test.rb
# The first query of a transactional test runs past its deadline, and
# abandon_connection keeps the invalidated transactions. Teardown sees no open
# transaction and calls reset!. PostgreSQLAdapter#reset! has no raw connection,
# so it calls connect!, whose verify! raises before the transactions are
# reset: on ab05a255bf9 teardown raises DeadlineExceededError on PostgreSQL,
# and the connection it checks in raises on every query. SQLite, Mysql2 and
# Trilogy alias reset! to reconnect! and pass.
require "cases/helper"

class ResetAfterDeadlineTest < ActiveRecord::TestCase
  def before_setup
    if ENV["PGDATABASE"] && !ENV["ARCONN"]
      ActiveRecord::Base.establish_connection(adapter: "postgresql", database: ENV.fetch("PGDATABASE"))
    end
    super
  end

  def test_first_query_past_the_deadline
    @connection = ActiveRecord::Base.lease_connection
    deadline = ActiveSupport::Deadline.new(60)
    ActiveSupport.with_deadline(deadline) do
      deadline.close
      assert_raises(ActiveRecord::DeadlineExceededError) { @connection.execute("SELECT 1") }
    end

    # What #59822 relies on: the abandoned transactions stay, so the next
    # statement raises rather than autocommits outside the fixture.
    assert_not_predicate @connection, :connected?
    assert_not_predicate @connection, :transaction_open?
    assert_equal 1, @connection.open_transactions
    assert_raises(ActiveRecord::DeadlineExceededError) { @connection.verify! }
    assert_raises(ActiveRecord::DeadlineExceededError) { @connection.execute("SELECT 2") }
  end

  def after_teardown
    super # teardown_transactional_fixtures calls reset! and unpins
    ActiveRecord::Base.with_connection do |connection|
      assert_same @connection, connection
      assert_equal 0, connection.open_transactions
      assert_equal 3, connection.select_value("SELECT 3")
    end
  end
end
