# frozen_string_literal: true

# A session that ends while a reader is inside FutureResult#result leaves the
# reader with an intent that has no adapter. Copy into activerecord/test/cases/
# of a rails/rails checkout, with load_async_helper.rb, and run:
#
#   cd activerecord && bin/test test/cases/session_ends_test.rb
#
# The assertions describe what happens today, so the test passes while the
# hazard exists. It is the trace of session_ends_elsewhere.cfg.
#
# FutureResult#result tests canceled? first, and execute_or_wait tests
# pending? with the mutex. A session that another thread ends in between makes
# the intent neither: nobody ran the query, @adapter is still nil, as
# async_schedule! left it, and ensure_result calls adapter.handle_warnings.
# The session belongs to the thread that scheduled the query, so the reader
# here is any other thread the future was handed to, or the request's own
# thread when something else ends its session.
require_relative "load_async_helper"

class SessionEndsTest < ActiveRecord::TestCase
  include LoadAsyncHelper
  self.use_transactional_tests = false

  test "a session that ends between canceled? and pending? gives the reader NoMethodError" do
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

    error = assert_raises(NoMethodError) { future.result }

    assert ended
    assert_match(/handle_warnings/, error.message)
    assert_nil intent.adapter, "nobody ran the query"
    assert_raises(ActiveRecord::FutureResult::Canceled) { future.result }
  end
end
