# frozen_string_literal: true

# What an interrupt does to a transaction, on a real PostgreSQL server
# (libpq's environment: PGDATABASE, PGHOST, PGUSER). Copy with
# postgresql_helper.rb into activerecord/test/cases/ and run there:
#
#   PGDATABASE=activerecord_unittest bin/test test/cases/interrupted_transaction_test.rb
#
# On 640e7706a24 (main) the two of BEGIN and the one of the lost connection
# fail. On c8d588726c5 (rails/rails#60105) every test fails but the second of
# BEGIN, with or without a cancel before reset and close. README.md has the
# four changes they pass with.
require_relative "postgresql_helper"

class InterruptedTransactionTest < ActiveRecord::TestCase
  include InterruptedQueryHelper
  self.use_transactional_tests = false

  def ids = @admin.exec("SELECT id FROM rf_rows ORDER BY id").column_values(0).map(&:to_i)

  # RolledBackStaysOut (FixA): the application gives the inner block one
  # second, rescues the timeout and goes on with the outer transaction
  def test_a_savepoint_block_that_timed_out_is_rolled_back
    new_pool.with_connection do |connection|
      connection.transaction do
        connection.execute("INSERT INTO rf_rows VALUES (1, 'outer')")
        begin
          Timeout.timeout(0.5) do
            connection.transaction(requires_new: true) do
              connection.execute("INSERT INTO rf_rows VALUES (2, 'inner')")
              connection.execute("INSERT INTO rf_rows SELECT 3, 'inner, timed out' FROM pg_sleep(1.5)")
            end
          end
        rescue Timeout::Error
        end
        connection.execute("INSERT INTO rf_rows VALUES (4, 'outer')")
      end
    end

    assert_equal [1, 4], ids, "the block that raised was committed"
  end

  # CommitReachesTransaction and CommitMeansCommitted (FixB): the
  # application rescues the timeout of a statement, and the block returns
  def test_a_transaction_that_returns_after_a_rescued_timeout_is_committed
    returned = false
    new_pool.with_connection do |connection|
      connection.transaction do
        connection.execute("INSERT INTO rf_rows VALUES (1, 'before')")
        begin
          Timeout.timeout(0.5) { connection.execute("SELECT pg_sleep(1.5)") }
        rescue Timeout::Error
        end
      end
      returned = true
    end

    assert returned
    assert_equal [1], ids, "the block returned, and nothing was committed"
  end

  # The same without an interrupt, on main too: the server ends the
  # connection, and the application rescues the error of its next statement
  def test_a_transaction_whose_connection_was_lost_does_not_return_as_if_committed
    pool = new_pool
    assert_raises(ActiveRecord::ConnectionNotEstablished, ActiveRecord::ConnectionFailed, "the block returned, and nothing was committed") do
      pool.with_connection do |connection|
        connection.transaction do
          connection.execute("INSERT INTO rf_rows VALUES (1, 'before')")
          @admin.exec("SELECT pg_terminate_backend(#{connection.select_value("SELECT pg_backend_pid()")})")
          wait_until { backends.empty? }
          begin
            connection.execute("INSERT INTO rf_rows VALUES (2, 'fails')")
          rescue ActiveRecord::ConnectionFailed
          end
        end
      end
    end
    assert_empty ids
  end

  # NoStrayTransaction (FixC): the interrupt arrives once the server has the
  # BEGIN and before Transaction#materialize! set @materialized. Nothing
  # rolls back, the connection goes back to the pool inside a transaction,
  # and what the next request writes there is never committed.
  def test_an_interrupt_after_begin_leaves_no_transaction_open
    pool = new_pool
    interrupt_at_return_of(pool, :begin_db_transaction)

    assert_empty backends("state LIKE 'idle in transaction%'"), "the connection went back to the pool inside a transaction"
    pool.with_connection { |connection| connection.execute("INSERT INTO rf_rows VALUES (2, 'the next request')") }
    assert_equal [2], ids, "the next request's row was not committed"
  end

  # the same while the reply of BEGIN is on its way
  def test_an_interrupt_during_begin_leaves_no_transaction_open
    pool = new_pool
    result = Thread.new do
      Thread.current.report_on_exception = false
      pool.with_connection do |connection|
        connection.select_value("SELECT 1")
        raw = connection.instance_variable_get(:@raw_connection)
        raw.define_singleton_method(:send_query) do |sql, *args|
          super(sql, *args).tap { raise Interrupted if sql.start_with?("BEGIN") }
        end
        connection.transaction { connection.execute("INSERT INTO rf_rows VALUES (1, 'never')") }
      end
    rescue Interrupted
      :interrupted
    end.value
    assert_equal :interrupted, result

    pool.with_connection { |connection| connection.execute("INSERT INTO rf_rows VALUES (2, 'the next request')") }
    assert_equal [2], ids, "the next request's row was not committed"
  end

  private
    # Runs a transaction block on a connection of +pool+ and raises
    # Interrupted in its thread when +method+ of the adapter returns.
    def interrupt_at_return_of(pool, method)
      result = Thread.new do
        Thread.current.report_on_exception = false
        trace = TracePoint.new(:return) { |tp| raise Interrupted if tp.method_id == method }
        pool.with_connection do |connection|
          connection.select_value("SELECT 1")
          trace.enable(target_thread: Thread.current)
          connection.transaction { connection.execute("INSERT INTO rf_rows VALUES (1, 'never')") }
        ensure
          trace.disable
        end
      rescue Interrupted
        :interrupted
      end.value
      assert_equal :interrupted, result
    end
end
