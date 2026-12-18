# frozen_string_literal: true

# Copy with postgresql_helper.rb into activerecord/test/cases/, then:
#   PGDATABASE=activerecord_unittest bin/test test/cases/abandon_rollback_test.rb
# abandon_live.cfg, RollbackEndsTransaction. rails/rails#59822's
# abandon_connection invalidates the transaction before disconnect! closes the
# connection. An interrupt from another thread between the two keeps the
# connection open; the invalidated transaction then sends no ROLLBACK, the
# connection is checked in inside it, and the next request's transaction
# commits the row the application rolled back. Open: fails on 218cc3ff974 and
# on 211bd692f8.
require_relative "postgresql_helper"

class AbandonRollbackTest < ActiveRecord::TestCase
  include InterruptedQueryHelper
  self.use_transactional_tests = false

  def test_an_interrupt_before_the_close_does_not_commit_the_rolled_back_row
    pool = new_pool(pool: 1)
    connection = pool.checkout
    target = Thread.current
    connection.transaction_manager.define_singleton_method(:abandon!) do |error|
      super(error)
      singleton_class.remove_method(:abandon!)
      # An interrupt from another thread as abandon! returns, before disconnect!.
      Thread.new { target.raise(Interrupted) }.join
    end
    interrupted = nil

    connection.transaction do
      connection.execute("INSERT INTO rf_rows (id) VALUES (1)")
      deadline = ActiveSupport::Deadline.new(60)
      begin
        ActiveSupport.with_deadline(deadline) do
          deadline.close
          connection.execute("SELECT 1")
        end
      rescue Interrupted => error
        interrupted = error
      end
      raise ActiveRecord::Rollback
    end
    assert interrupted, "the interrupt did not arrive"
    pool.checkin connection

    # The next request on the pool's one connection.
    pool.with_connection do |next_connection|
      next_connection.transaction { next_connection.execute("INSERT INTO rf_rows (id) VALUES (2)") }
    end

    assert_equal ["2"], @admin.exec("SELECT id FROM rf_rows ORDER BY id").values.flatten,
      "the next request's transaction committed the row the application rolled back"
  end
end
