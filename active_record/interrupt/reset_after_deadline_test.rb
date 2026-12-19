# frozen_string_literal: true

# Replays rails/rails#60742, a sequence on one thread, not a finding of the
# model. Copy into activerecord/test/cases/ and run on each adapter:
#   ARCONN=postgresql bin/test test/cases/reset_after_deadline_test.rb
# or run it in place with PGDATABASE set, as the top-level README says.
# A transactional test whose first query runs past its deadline: teardown sees
# no open transaction and calls reset!. PostgreSQLAdapter#reset! has no raw
# connection, so it calls connect!, whose verify! raises in raise_if_aborted
# before the transactions are reset, and the pinned connection goes back to
# the pool with them. Fails on PostgreSQL on d0ff10196b6 and passes on
# b0e3b735073, the merge of #60742, which resets the transactions first.
# SQLite, Mysql2 and Trilogy alias reset! to reconnect! and pass on both.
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
