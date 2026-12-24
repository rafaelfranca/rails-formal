# frozen_string_literal: true

# Reproduces the trace TLC finds with reader_touches.cfg. Copy into
# activerecord/test/cases/ of a rails/rails checkout, with
# load_async_helper.rb, and run:
#
#   cd activerecord && bin/test test/cases/reader_touches_test.rb
#
# The assertions describe what happens today, so the test passes while the
# hazard exists.
#
# rails/rails#60600 moved the cast to the thread that holds the connection.
# ensure_result still calls handle_warnings on the executor's connection, from
# the reader, after the executor checked it in: another thread may own it.
#
# The second test is the same with a warning and ActiveRecord.db_warnings_action
# set, which is when handle_warnings does more than return: the reader calls the
# private warning_ignored? of that connection, and then the action. SQLite has
# no warnings, so the test makes collect_warnings return one. With the design of
# the README (the thread that ran the query drops the ignored warnings) both
# tests fail: the first has no handle_warnings to wrap, and in the second the
# executor asks, while it owns the connection.
require_relative "load_async_helper"

class ReaderTouchesTest < ActiveRecord::TestCase
  include LoadAsyncHelper
  self.use_transactional_tests = false

  test "the reader handles the warnings of a scheduled query on a connection another thread holds" do
    touches = Concurrent::Array.new
    wrap(:handle_warnings) do |original, intent, warnings|
      touches << [self, owner, ActiveSupport::IsolatedExecutionState.context] if intent.processed_sql.include?("reader_touches")
      original.call(intent, warnings)
    end

    future = @connection.select_all("SELECT 1 AS reader_touches", async: true)
    wait_for_executor
    executors_connection = future.instance_variable_get(:@intent).adapter

    holds = Queue.new
    release = Queue.new
    other = Thread.new do
      connection = @connection.pool.checkout
      holds << connection
      release.pop
      @connection.pool.checkin(connection)
    end
    assert_same executors_connection, holds.pop, "the third thread got the executor's connection"

    assert_equal [[1]], future.result.rows
    assert_equal [[executors_connection, other, @main]], touches,
      "the reader called handle_warnings on the connection the third thread holds"
  ensure
    release << true
    other&.join(5)
  end

  test "with a warnings action, the reader asks a connection another thread holds whether to ignore a warning" do
    action_was = ActiveRecord.db_warnings_action
    release = Queue.new
    asked = Concurrent::Array.new
    handled = Concurrent::Array.new
    warns = true
    wrap(:collect_warnings, :private) do |original, result|
      warns ? [ActiveRecord::SQLWarning.new("reader_touches warning", "01000", "WARNING", nil, pool)] : original.call(result)
    end
    wrap(:warning_ignored?, :private) do |original, warning|
      asked << [self, owner, ActiveSupport::IsolatedExecutionState.context]
      original.call(warning)
    end
    ActiveRecord.db_warnings_action = ->(warning) { handled << [warning.message, warning.sql, Thread.current] }

    future = @connection.select_all("SELECT 1 AS reader_touches", async: true)
    wait_for_executor
    warns = false
    executors_connection = future.instance_variable_get(:@intent).adapter

    holds = Queue.new
    other = Thread.new do
      connection = @connection.pool.checkout
      holds << connection
      release.pop
      @connection.pool.checkin(connection)
    end
    assert_same executors_connection, holds.pop, "the third thread got the executor's connection"
    assert_empty asked, "nobody asked before the read"

    assert_equal [[1]], future.result.rows
    assert_equal [[executors_connection, other, @main]], asked,
      "the reader called warning_ignored? on the connection the third thread holds"
    assert_equal [["reader_touches warning", "SELECT 1 AS reader_touches", @main]], handled,
      "the action ran once, on the reader"
  ensure
    ActiveRecord.db_warnings_action = action_was || :ignore
    release << true
    other&.join(5)
  end
end
