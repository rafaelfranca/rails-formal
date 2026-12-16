# frozen_string_literal: true

# What an interrupt does to a transaction, on a real PostgreSQL server
# (libpq's environment: PGDATABASE, PGHOST, PGUSER). Copy with
# postgresql_helper.rb into activerecord/test/cases/ and run there:
#
#   PGDATABASE=activerecord_unittest bin/test test/cases/interrupted_transaction_test.rb
#
# rails/rails#60105 merged as bd1d29a32690. On its first parent, 5431776e9964,
# the one of the lost connection fails, which the merge fixes, and the two
# of BEGIN and the last three, which are open. The first two tests pass on
# both: they fail on 9df8cafbd96e, the first commit of #60105 alone. On the
# merge the one of two interrupts, the first of BEGIN and the last three
# fail. rails/rails#60545 merged as 599c887858bc: the first of BEGIN fails
# on its first parent, bda154313d6a, and passes on it. rails/rails#60561
# merged as 2a215b2ee499: the one of two interrupts fails on 599c887858bc
# and passes on it. rails/rails#60562 merged as 96a9114192cb: the two of a
# connect fail on 2a215b2ee499 and pass on it. rails/rails#60564 merged as
# d02ce181e085: the last one fails on its first parent, b838d9f53831, and
# passes on it.
# rails/rails#60594 merged as c1c937c7c141: the two of interrupts
# that leave a transaction open fail on its first parent, bc6dccadaa84, and
# pass on it. rails/rails#60598 merged as 8b2071180a6a: the one of an
# interrupt of an inner block fails on its first parent, 3d88a5c20e4f, and
# passes on it.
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

  # CommitReachesTransaction with two interrupts, before #60561: the first
  # abandons the first statement of the block, and the second arrives in the
  # rescue of perform_sync_attempt before dirty_current_transaction. The
  # transaction stays clean, so the COMMIT reconnected all the same.
  def test_a_transaction_that_returns_after_two_interrupts_is_committed
    returned = false
    new_pool.with_connection do |connection|
      connection.select_value("SELECT 1")
      armed = true
      connection.singleton_class.prepend(Module.new do
        define_method(:dirty_current_transaction) do
          if armed && @raw_connection.transaction_status == PG::PQTRANS_ACTIVE
            armed = false
            raise Interrupted
          end
          super()
        end
      end)
      begin
        connection.transaction do
          begin
            Timeout.timeout(0.5) { connection.execute("INSERT INTO rf_rows SELECT 1, 'abandoned' FROM pg_sleep(1.5)") }
          rescue Interrupted
          end
        end
        returned = true
      rescue ActiveRecord::ActiveRecordError
        # raising is fine: the block did not return as if committed
      end
      assert_not armed, "the second interrupt never arrived"
    end

    sleep 1.5 # the abandoned statement ends, or was cancelled
    assert_equal [1], ids, "the block returned, and nothing was committed" if returned
  end

  # The same without an interrupt, on main too: the server ends the
  # connection, and the application rescues the error of its next statement
  def test_a_transaction_whose_connection_was_lost_does_not_return_as_if_committed
    pool = new_pool
    reached_the_end = false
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
          reached_the_end = true
        end
      end
    end
    assert reached_the_end, "the error did not come from the COMMIT"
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
    assert_equal 1, pool.connections.size, "the connection was thrown away"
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
        # once: the rollback sends BEGIN again before its ROLLBACK
        interrupt = true
        raw.define_singleton_method(:send_query) do |sql, *args|
          super(sql, *args).tap { (interrupt = false; raise Interrupted) if interrupt && sql.start_with?("BEGIN") }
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

  # NoAutocommit, before #60562: the interrupt arrives while reconnect! runs
  # configure_connection for the connect of the first BEGIN. Its rescue calls
  # disconnect!, which replaces the TransactionManager, and the application
  # rescues the interrupt and goes on inside its block.
  def test_a_block_that_rescues_an_interrupted_connect_stays_in_its_transaction
    interrupt = true
    new_pool.with_connection do |connection|
      connection.singleton_class.prepend(Module.new do
        define_method(:configure_connection) do
          super()
          (interrupt = false; raise Interrupted) if interrupt
        end
      end)
      connection.transaction do
        begin
          connection.execute("INSERT INTO rf_rows VALUES (1, 'interrupted')")
        rescue Interrupted
        end
        connection.execute("INSERT INTO rf_rows VALUES (2, 'after the rescue')")
        raise ActiveRecord::Rollback
      end
    rescue ActiveRecord::ActiveRecordError
      # raising here would do too
    end

    assert_empty ids, "a row written inside a block that rolled back was committed"
  end

  # The same without an interrupt (before_60562 by another route): the server
  # ends the new connection while it is configured, and the application
  # rescues the error of its statement.
  def test_a_block_that_rescues_a_failed_connect_stays_in_its_transaction
    failures = 1
    new_pool(connection_retries: 0).with_connection do |connection|
      connection.singleton_class.prepend(Module.new do
        define_method(:configure_connection) do
          super()
          if failures > 0
            failures -= 1
            raise ActiveRecord::ConnectionFailed, "the server closed the connection"
          end
        end
      end)
      connection.transaction do
        begin
          connection.execute("INSERT INTO rf_rows VALUES (1, 'fails')")
        rescue ActiveRecord::ConnectionFailed
        end
        connection.execute("INSERT INTO rf_rows VALUES (2, 'after the rescue')")
        raise ActiveRecord::Rollback
      end
    rescue ActiveRecord::ActiveRecordError
    end

    assert_empty ids, "a row written inside a block that rolled back was committed"
  end

  # NoLeakedSocket, before rails/rails#60564: the rollback of the inner
  # block is interrupted, so throw_away! removes the connection from the
  # pool and closes it. The rollback of the outer block connected it again,
  # and nothing closed that socket.
  def test_a_connection_thrown_away_by_an_inner_block_is_not_connected_again
    pool = new_pool
    connection = nil
    assert_raises(Interrupted) do
      pool.with_connection do |conn|
        connection = conn
        conn.transaction do
          conn.execute("INSERT INTO rf_rows VALUES (1, 'outer')")
          conn.transaction(requires_new: true) do
            conn.execute("INSERT INTO rf_rows VALUES (2, 'inner')")
            conn.define_singleton_method(:exec_rollback_to_savepoint) do |*|
              singleton_class.send(:remove_method, :exec_rollback_to_savepoint)
              raise Interrupted
            end
            raise "the block fails"
          end
        end
      end
    end

    assert_not_includes pool.connections, connection
    assert_not_predicate connection, :connected?, "the pool does not have the connection, and it is connected"
  end

  # NoStrayTransaction with three interrupts (before_60594 by another route),
  # before rails/rails#60594: the first arrives once the server has the BEGIN,
  # the second in the rollback, and the third in the ensure of
  # within_new_transaction, as throw_away! is called and before it defers
  # interrupts. Nothing of throw_away! ran, and the connection went back to
  # the pool inside the transaction.
  #
  # The interrupts are Thread#raise, which Thread.handle_interrupt defers, so
  # a mask that begins before the ensure holds the third back.
  def test_three_interrupts_leave_no_transaction_open
    pool = new_pool
    points = [[:return, :begin_db_transaction], [:call, :rollback_db_transaction], [:call, :throw_away!]]
    result = Thread.new do
      Thread.current.report_on_exception = false
      trace = TracePoint.new(:call, :return) do |tp|
        if points.first == [tp.event, tp.method_id]
          points.shift
          Thread.current.raise(Interrupted)
        end
      end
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
    assert_empty points, "an interrupt never arrived"

    # a backend whose socket was closed takes a moment to end
    wait_until("the connection went back to the pool inside a transaction", timeout: 2) { backends("state LIKE 'idle in transaction%'").empty? }
    pool.with_connection { |connection| connection.execute("INSERT INTO rf_rows VALUES (2, 'the next request')") }
    assert_equal [2], ids, "the next request's row was not committed"
  end

  # The same with two: the block returns, and the first interrupt arrives in
  # the ensure before commit_transaction is called, where no rescue rolls
  # back. What the block wrote is still in the transaction the next request
  # joins.
  def test_two_interrupts_after_the_block_leave_no_transaction_open
    pool = new_pool
    points = [[:c_call, :status], [:call, :throw_away!]]
    result = Thread.new do
      Thread.current.report_on_exception = false
      trace = TracePoint.new(:call, :c_call) do |tp|
        if points.first == [tp.event, tp.method_id] && (tp.event == :call || Thread === tp.self)
          points.shift
          Thread.current.raise(Interrupted)
        end
      end
      pool.with_connection do |connection|
        connection.select_value("SELECT 1")
        connection.transaction do
          connection.execute("INSERT INTO rf_rows VALUES (1, 'never')")
          trace.enable(target_thread: Thread.current)
        end
      ensure
        trace.disable
      end
    rescue Interrupted
      :interrupted
    end.value
    assert_equal :interrupted, result
    assert_empty points, "an interrupt never arrived"

    # a backend whose socket was closed takes a moment to end
    wait_until("the connection went back to the pool inside a transaction", timeout: 2) { backends("state LIKE 'idle in transaction%'").empty? }
    pool.with_connection { |connection| connection.execute("INSERT INTO rf_rows VALUES (2, 'the next request')") }
    assert_equal [2], ids, "the next request's row was not committed"
  end

  # CommitMeansCommitted (before_60598), before rails/rails#60598: a block with requires_new
  # returns, and an interrupt arrives in the ensure before its
  # commit_transaction is called, which the application rescues around that
  # block. Its savepoint stays on the stack, so the commit_transaction of
  # the outer block takes it for its own and sends no COMMIT, and the
  # ensure then throws the connection away: the outer block returns, and
  # nothing is committed. Here the inner block sent nothing, and one
  # interrupt is enough; the model, whose inner block sends a statement,
  # takes two.
  def test_a_block_that_returns_after_an_interrupt_of_an_inner_block_is_committed
    pool = new_pool
    interrupt = true
    returned = false
    Thread.new do
      Thread.current.report_on_exception = false
      trace = TracePoint.new(:c_call) do |tp|
        if interrupt && tp.method_id == :status && Thread === tp.self
          interrupt = false
          Thread.current.raise(Interrupted)
        end
      end
      pool.with_connection do |connection|
        connection.transaction do
          connection.execute("INSERT INTO rf_rows VALUES (1, 'outer')")
          begin
            connection.transaction(requires_new: true) { trace.enable(target_thread: Thread.current) }
          rescue Interrupted
          ensure
            trace.disable
          end
        end
        returned = true
      end
    rescue ActiveRecord::ActiveRecordError
      # raising is fine: the block did not return as if committed
    end.join
    assert_not interrupt, "the interrupt never arrived"

    assert_equal [1], ids, "the block returned, and nothing was committed" if returned
  end

  private
    # Runs a transaction block on a connection of +pool+ and raises
    # Interrupted in its thread when +method+ of the adapter returns.
    def interrupt_at_return_of(pool, method)
      result = Thread.new do
        Thread.current.report_on_exception = false
        # once: a rollback that is interrupted too throws the connection away,
        # which is another way to leave no transaction open
        trace = TracePoint.new(:return) { |tp| (trace.disable; raise Interrupted) if tp.method_id == method }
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
