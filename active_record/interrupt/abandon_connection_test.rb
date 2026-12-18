# frozen_string_literal: true

# Copy into activerecord/test/cases/ and run:
#   bin/test -a sqlite3 test/cases/abandon_connection_test.rb
# The unmasked test fails on 218cc3ff974 and passes on 211bd692f8.
require "cases/helper"
require "active_record/connection_adapters/sqlite3_adapter"
require "tmpdir"

class AbandonConnectionTest < ActiveRecord::TestCase
  class Interrupted < Exception; end

  self.use_transactional_tests = false

  def test_a_write_after_rescuing_an_interrupt_while_abandoning_does_not_autocommit
    assert_abandoned_transaction(masked: false)
  end

  def test_abandoning_does_not_override_the_callers_interrupt_mask
    assert_abandoned_transaction(masked: true)
  end

  private
    def assert_abandoned_transaction(masked:)
      Dir.mktmpdir do |directory|
        # Reconnecting must see the same table, not a fresh in-memory database.
        database = File.join(directory, "abandon.sqlite3")
        connection = ActiveRecord::ConnectionAdapters::SQLite3Adapter.new(database: database)
        connection.execute("CREATE TABLE writes (id INTEGER NOT NULL)")
        original_manager = connection.transaction_manager
        query_error = write_error = manager = open_transactions = nil
        transaction_returned = false

        run_transaction = proc do
          connection.transaction do
            connection.materialize_transactions
            begin
              execute_past_deadline(connection)
            rescue Interrupted, ActiveRecord::DeadlineExceededError => error
              query_error = error
            end

            manager = connection.transaction_manager
            open_transactions = connection.open_transactions
            begin
              connection.execute("INSERT INTO writes VALUES (1)")
            rescue ActiveRecord::DeadlineExceededError => error
              write_error = error
            end
            raise ActiveRecord::Rollback
          end
          transaction_returned = true
        end

        if masked
          begin
            Thread.handle_interrupt(Object => :never, &run_transaction)
          rescue Interrupted => error
            deferred_interrupt = error
          end
        else
          run_transaction.call
        end

        # Check the outcome from a second connection before checking Rails' bookkeeping.
        SQLite3::Database.new(database, readonly: true) do |reader|
          assert_equal 0, reader.get_first_value("SELECT COUNT(*) FROM writes"),
            "the write after the rescue escaped the transaction's rollback"
        end
        assert_same original_manager, manager
        assert_equal 1, open_transactions
        assert_equal 0, connection.open_transactions
        assert_instance_of ActiveRecord::DeadlineExceededError, write_error
        if masked
          assert_instance_of ActiveRecord::DeadlineExceededError, query_error
          assert transaction_returned, "the interrupt arrived before leaving the caller's mask"
          assert_instance_of Interrupted, deferred_interrupt
        else
          assert_instance_of Interrupted, query_error
        end
      ensure
        connection&.disconnect!
      end
    end

    def execute_past_deadline(connection)
      deadline = ActiveSupport::Deadline.new(60)
      target = Thread.current
      ActiveSupport.with_deadline(deadline) do
        deadline.close
        connection.define_singleton_method(:disconnect!) do
          super()
          # The raw connection is now closed and the manager has been replaced.
          singleton_class.remove_method(:disconnect!)
          sender = Thread.new { target.raise(Interrupted) }
          # Wait here so the interrupt is already queued if the caller masks it.
          unless sender.join(5)
            sender.kill
            raise "interrupt sender did not finish"
          end
        end
        connection.execute("SELECT 1")
      end
    end
end
