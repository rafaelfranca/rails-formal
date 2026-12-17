# frozen_string_literal: true

# A session that another thread ends before anybody ran the query, and its fix,
# rails/rails#60672 (design 5 of this model). Copy into activerecord/test/cases/
# of a rails/rails checkout, with load_async_helper.rb, and run:
#
#   cd activerecord && bin/test test/cases/session_ends_test.rb
#
# The first two tests assert the fix: they pass on 3b1392186d0, the merge, and
# fail on 7e7389cdaaa, its first parent. Both are before_60672.cfg: the second
# is the trace TLC reports, the first the same hazard one call later. The third
# is a control, which passes on both.
#
# Before #60672 the intent was neither pending nor canceled in either window:
# nobody had run the query, @adapter was still nil, as async_schedule! left
# it, and future_result called adapter.async_enabled?, or ensure_result
# adapter.handle_warnings: NoMethodError. A scheduled query now always gets a
# FutureResult, and execute_or_wait raises Canceled for an intent that is not
# pending and has neither a result nor an adapter.
require_relative "load_async_helper"

class SessionEndsTest < ActiveRecord::TestCase
  include LoadAsyncHelper
  self.use_transactional_tests = false

  test "#60672: a session that ends between canceled? and pending? gives the reader Canceled" do
    sent = record_queries("session_ends")
    future, intent = schedule_held_back("SELECT 1 AS session_ends")
    session = intent.session
    ended = false
    # the pending? of execute_or_wait, which runs with the mutex
    intent.define_singleton_method(:pending?) do
      if !ended && caller_locations(1, 1).first.label.include?("execute_or_wait")
        ended = true
        Thread.new { session.finalize }.join
      end
      super()
    end

    assert_raises(ActiveRecord::FutureResult::Canceled) { future.result }

    assert ended
    assert_nil intent.adapter, "nobody ran the query"
    assert_empty sent
    assert_raises(ActiveRecord::FutureResult::Canceled) { future.result }
  end

  # The trace TLC reports: the session ends after the query was posted and
  # before select_all has built the future.
  test "#60672: a session that ends before select_all returns gives a future that is canceled" do
    sent = record_queries("session_ends")
    pool = @connection.pool
    session = ActiveRecord::Base.asynchronous_queries_session
    pool.define_singleton_method(:schedule_query) { |_| Thread.new { session.finalize }.join }

    future = @connection.select_all("SELECT 2 AS session_ends", async: true)

    assert_instance_of ActiveRecord::FutureResult, future
    assert_predicate future, :canceled?
    assert_raises(ActiveRecord::FutureResult::Canceled) { future.result }
    assert_empty sent
  ensure
    pool.singleton_class.send(:remove_method, :schedule_query)
  end

  # A control: a query the executor ran is read after its session ended only
  # by a reader that was already past canceled?, and that reader gets the rows.
  test "a session that ends after the executor ran the query leaves the reader its rows" do
    future, intent = schedule_held_back("SELECT 3 AS session_ends")
    # The reader missed the fast path. The executor wins the mutex, runs
    # the query, and the session ends before the reader acquires it.
    intent.instance_variable_get(:@mutex).define_singleton_method(:synchronize) do |&block|
      Thread.new { intent.execute_or_skip; intent.session.finalize }.value
      super(&block)
    end

    assert_equal [[3]], future.result.rows
    assert_predicate future, :canceled?
  end
end
