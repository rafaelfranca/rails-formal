# frozen_string_literal: true

# Copy with postgresql_helper.rb into activerecord/test/cases/, then:
#   PGDATABASE=activerecord_unittest bin/test test/cases/abandon_rollback_test.rb
# before_60738.cfg, RollbackEndsTransaction. An interrupt from another thread
# before the close used to leave an invalidated transaction on the open
# connection. It sent no ROLLBACK and the next request committed its row.
# #60738 invalidates only after the close; fails on 89f8c447ae4 and passes on
# ab05a255bf9.
require_relative "postgresql_helper"

class AbandonRollbackTest < ActiveRecord::TestCase
  include InterruptedQueryHelper
  self.use_transactional_tests = false

  def test_an_interrupt_before_the_close_does_not_commit_the_rolled_back_row
    pool = new_pool(pool: 1)
    connection = pool.checkout
    target = Thread.current
    connection.define_singleton_method(:disconnect!) do
      singleton_class.remove_method(:disconnect!)
      # An interrupt from another thread before the close.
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
