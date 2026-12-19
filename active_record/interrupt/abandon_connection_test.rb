# frozen_string_literal: true

# Copy into activerecord/test/cases/ and run:
#   bin/test -a sqlite3 test/cases/abandon_connection_test.rb
# before_59822, before_59822_write: the unmasked test replays rails/rails#59822's
# ensure; it fails on its first parent bc248ac993c (no abandon_connection) and
# on its head 218cc3ff974, and passes on 9fd9f601e0e. before_60738: the tests
# of an interrupt before and after the close replay #60738; they fail on
# 89f8c447ae4 and pass on ab05a255bf9. Open (abandon_gap): an interrupt at the
# ensure's write back, which only a line hook delivers; fails on every sha.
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

  def test_a_write_after_an_interrupt_following_the_close_raises_connection_not_established
    assert_instance_of ActiveRecord::ConnectionNotEstablished, assert_abandoned_transaction(masked: false)
  end

  def test_an_interrupt_at_the_ensure_assignment_keeps_the_abandoned_transactions
    with_connection do |connection, database|
      target = Thread.current
      trace = TracePoint.new(:line) do |tp|
        next unless tp.method_id == :abandon_connection &&
          File.readlines(tp.path)[tp.lineno - 1].include?("@transaction_manager = transactions")
        trace.disable
        Thread.new { target.raise(Interrupted) }.join
      end
      rescued_then_rollback(connection) { trace.enable(target_thread: target) { execute_past_deadline(connection, hook: false) } }

      assert_equal 0, count(database), "the write after the rescue escaped the transaction's rollback"
    end
  end

  def test_an_interrupt_before_the_close_leaves_no_transaction_open
    with_connection do |connection, _database|
      target = Thread.current
      connection.define_singleton_method(:disconnect!) do
        singleton_class.remove_method(:disconnect!)
        # An interrupt from another thread before the close.
        Thread.new { target.raise(Interrupted) }.join
      end
      rescued_then_rollback(connection) { execute_past_deadline(connection, hook: false) }

      assert_equal 0, connection.open_transactions
      assert_not connection.raw_connection.transaction_active?,
        "the outer rollback left the server's transaction open"
    end
  end

  private
    def with_connection
      Dir.mktmpdir do |directory|
        database = File.join(directory, "abandon.sqlite3")
        connection = ActiveRecord::ConnectionAdapters::SQLite3Adapter.new(database: database)
        connection.execute("CREATE TABLE writes (id INTEGER NOT NULL)")
        yield connection, database
      ensure
        connection&.disconnect!
      end
    end

    def rescued_then_rollback(connection)
      interrupted = false
      connection.transaction do
        connection.execute("INSERT INTO writes VALUES (1)")
        begin
          yield
        rescue Interrupted
          interrupted = true
        end
        assert interrupted, "the interrupt did not arrive"
        begin
          connection.execute("INSERT INTO writes VALUES (2)")
        rescue ActiveRecord::DeadlineExceededError
        end
        raise ActiveRecord::Rollback
      end
    end

    def count(database)
      reader = SQLite3::Database.new(database, readonly: true)
      reader.get_first_value("SELECT COUNT(*) FROM writes")
    ensure
      reader&.close
    end

    def assert_abandoned_transaction(masked:)
      Dir.mktmpdir do |directory|
        # Reconnecting must see the same table, not a fresh in-memory database.
        database = File.join(directory, "abandon.sqlite3")
        connection = ActiveRecord::ConnectionAdapters::SQLite3Adapter.new(database: database)
        assert connection.respond_to?(:abandon_connection), "no abandon_connection before rails/rails#59822"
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
            rescue ActiveRecord::DeadlineExceededError, ActiveRecord::ConnectionNotEstablished => error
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
        if masked
          assert_instance_of ActiveRecord::DeadlineExceededError, write_error
          assert_instance_of ActiveRecord::DeadlineExceededError, query_error
          assert transaction_returned, "the interrupt arrived before leaving the caller's mask"
          assert_instance_of Interrupted, deferred_interrupt
        else
          assert_instance_of Interrupted, query_error
        end
        write_error
      ensure
        connection&.disconnect!
      end
    end

    def execute_past_deadline(connection, hook: true)
      deadline = ActiveSupport::Deadline.new(60)
      target = Thread.current
      ActiveSupport.with_deadline(deadline) do
        deadline.close
        hook && connection.define_singleton_method(:disconnect!) do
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
