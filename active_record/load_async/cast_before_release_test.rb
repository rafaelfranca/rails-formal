# frozen_string_literal: true

# The trace TLC finds with before_60600.cfg, and its fix, rails/rails#60600.
# Copy into activerecord/test/cases/ of a rails/rails checkout, with
# load_async_helper.rb, and run:
#
#   cd activerecord && bin/test test/cases/cast_before_release_test.rb
#
# The test asserts the fix: it fails before rails/rails#60600 and passes
# after it.
#
# The reader casts the result of a scheduled query. Before #60600 it did so on
# the connection the executor had used, after the executor checked it in: a
# third thread could have checked that connection out, and a cast can send a
# query (on PostgreSQL an unknown type OID loads its type).
require_relative "load_async_helper"

class CastBeforeReleaseTest < ActiveRecord::TestCase
  include LoadAsyncHelper
  self.use_transactional_tests = false

  test "the result of a scheduled query is cast by the thread that holds its connection" do
    casts = Concurrent::Array.new
    wrap(:cast_result, :private) do |original, raw_result|
      casts << [owner, ActiveSupport::IsolatedExecutionState.context]
      original.call(raw_result)
    end

    future = @connection.select_all("SELECT 1 AS cast_before_release", async: true)
    wait_for_executor
    intent = future.instance_variable_get(:@intent)
    executors_connection = intent.adapter
    assert_not_same @connection, executors_connection

    # another thread takes the connection the executor used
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
    assert_not_empty casts
    casts.each do |owner, context|
      assert_same context, owner, "the result was cast on a connection that #{owner.inspect} holds"
    end
  ensure
    release << true
    other&.join(5)
  end
end
