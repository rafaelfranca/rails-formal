# frozen_string_literal: true

# FutureResult#cancel does not cancel. Copy into activerecord/test/cases/ of a
# rails/rails checkout, with load_async_helper.rb, and run:
#
#   cd activerecord && bin/test test/cases/cancel_test.rb
#
# The assertions describe what happens today, so the test passes while the
# hazard exists. It needs no interleaving: the model has it as
# cancel_still_sent.cfg only to say what cancel does on main.
#
# QueryIntent#cancel sets @error and nothing else, so pending? stays true:
# the executor still sends the query, and the reader gets its rows.
require_relative "load_async_helper"

class CancelTest < ActiveRecord::TestCase
  include LoadAsyncHelper
  self.use_transactional_tests = false

  test "a cancelled query is still sent, and its result still read" do
    sent = record_queries("cancel_test")
    future, intent = schedule_held_back("SELECT 1 AS cancel_test")

    future.cancel

    assert_predicate future, :pending?, "the cancelled future is still pending"
    assert_not_predicate future, :canceled?, "and is not canceled"
    assert_instance_of ActiveRecord::FutureResult::Canceled, intent.error

    Thread.new { intent.execute_or_skip }.join # the executor's job

    assert_equal [:executor], sent, "the executor sent the cancelled query"
    assert_equal [[1]], future.result.rows, "and the reader gets rows rather than Canceled"
  end
end
