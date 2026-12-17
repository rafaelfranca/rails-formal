# frozen_string_literal: true

# FutureResult#cancel cancels: rails/rails#60648. Copy into
# activerecord/test/cases/ of a rails/rails checkout, with
# load_async_helper.rb, and run:
#
#   cd activerecord && bin/test test/cases/cancel_test.rb
#
# The first test asserts the fix: it passes on fa97e1c4ddc, the merge, and
# fails on c1d14b9800a, its first parent. It needs no interleaving: the model
# has it as before_60648.cfg only to say what cancel did.
#
# Before #60648 QueryIntent#cancel set @error and nothing else, so pending?
# stayed true: the executor still sent the query, and the reader got its rows.
# It now settles the intent with the mutex, unless whoever holds the mutex is
# running the query.
require_relative "load_async_helper"

class CancelTest < ActiveRecord::TestCase
  include LoadAsyncHelper
  self.use_transactional_tests = false

  test "#60648: a cancelled query is not sent, and reading it raises Canceled" do
    sent = record_queries("cancel_test")
    future, intent = schedule_held_back("SELECT 1 AS cancel_test")

    future.cancel

    assert_not_predicate future, :pending?
    Thread.new { intent.execute_or_skip }.join # the executor's job
    assert_empty sent
    assert_raises(ActiveRecord::FutureResult::Canceled) { future.result }
    assert_raises(ActiveRecord::FutureResult::Canceled) { future.result }
  end

  # A control, which passes before #60648 too.
  test "cancel does nothing to a query the executor is running" do
    main = @main
    sending = Concurrent::Event.new
    cancelled = Concurrent::Event.new
    wrap(:perform_query, :private) do |original, raw_connection, intent|
      if Thread.current != main && intent.processed_sql.include?("cancel_test")
        sending.set
        cancelled.wait(5)
      end
      original.call(raw_connection, intent)
    end

    future = @connection.select_all("SELECT 3 AS cancel_test", async: true)
    intent = future.instance_variable_get(:@intent)
    assert sending.wait(5), "the executor did not get to the query"
    future.cancel
    # cancel did not wait for the mutex: the executor still holds it, and has
    # not sent the query
    assert_predicate intent.instance_variable_get(:@mutex), :locked?
    assert_not_predicate intent, :raw_result_available?
    cancelled.set

    assert_equal [[3]], future.result.rows
  end
end
