# frozen_string_literal: true

# Replays on the real adapter the trace TLC finds for DeadlineRespected
# (before_60315.cfg). Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/retry_deadline_test.rb
#
# The assertions describe the fixed behaviour. The re-send after
# retry_deadline was fixed by https://github.com/rails/rails/pull/60315: the
# tests fail on its parent commit (d05a6d4f15de, the first parent of its
# merge a7dacf7e03ac).
require "cases/helper"

class RetryDeadlineTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  DEADLINE = 0.5

  setup do
    @connection = ActiveRecord::Base.connection_pool.send(:new_connection)
    @connection.define_singleton_method(:backoff) { |_| }
    @connection.define_singleton_method(:retry_deadline) { DEADLINE }
    @connection.connect!

    # The first reconnect takes more than the rest of the deadline and fails;
    # reconnect! retries it with a budget of its own, and the second succeeds.
    connects = 0
    @connection.define_singleton_method(:reconnect) do
      connects += 1
      if connects == 1
        sleep DEADLINE * 0.6
        raise ActiveRecord::ConnectionFailed, "connection refused"
      end
      super()
    end
  end

  teardown do
    @connection.disconnect!
  end

  # retry_deadline was checked when a query failed, against the budget of
  # that query. The reconnect that follows has a budget and a deadline of its
  # own, so a query and a connect that each failed within the deadline added
  # up, and the query was sent again after it. Now the query's deadline is
  # checked again after the reconnect.
  test "with_raw_connection does not send a query again once a reconnect took it past retry_deadline" do
    sent = 0
    error = assert_raises(ActiveRecord::ConnectionFailed) do
      @connection.send(:with_raw_connection, allow_retry: true) do
        sent += 1
        if sent == 1
          sleep DEADLINE * 0.6
          raise ActiveRecord::ConnectionFailed, "connection dropped"
        end
      end
    end

    assert_equal 1, sent, "the query was sent again after retry_deadline"
    assert_equal "connection dropped", error.message
    assert_predicate @connection, :active?
  end

  test "a query intent is not sent again once a reconnect took it past retry_deadline" do
    sent = 0
    @connection.define_singleton_method(:perform_query) do |raw_connection, intent|
      if intent.raw_sql == "SELECT 1 AS retried"
        sent += 1
        if sent == 1
          sleep DEADLINE * 0.6
          raise ActiveRecord::ConnectionFailed, "connection dropped"
        end
      end
      super(raw_connection, intent)
    end

    error = assert_raises(ActiveRecord::ConnectionFailed) do
      @connection.select_all("SELECT 1 AS retried", "SQL", allow_retry: true).to_a
    end

    assert_equal 1, sent, "the query was sent again after retry_deadline"
    assert_equal "connection dropped", error.message
    assert_predicate @connection, :active?
  end
end
