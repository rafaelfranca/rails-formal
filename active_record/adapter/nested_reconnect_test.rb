# frozen_string_literal: true

# Replays on the real adapter the trace TLC finds for BoundedDepth
# (before_59567.cfg). Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/nested_reconnect_test.rb
#
# The assertions describe the fixed behaviour. The nesting was fixed by
# https://github.com/rails/rails/pull/59567: the test fails on its parent
# commit (a2aca560779, the first parent of its merge 1afd4d07a81).
require "cases/helper"

class NestedReconnectTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    @connection = ActiveRecord::Base.connection_pool.send(:new_connection)
    @connection.define_singleton_method(:backoff) { |_| }
    @connection.connect!
  end

  teardown { @connection.disconnect! }

  # The server accepts every connect and drops the query configure_connection
  # sends. Before the fix that query reconnected by itself, inside the
  # reconnect! that was configuring the connection, with a retry budget of its
  # own: the stack grew until SystemStackError.
  test "a query whose reconnect loses every configure query raises ConnectionFailed" do
    configures = 0
    @connection.define_singleton_method(:configure_connection) do
      configures += 1
      with_raw_connection(allow_retry: true, materialize_transactions: false) do
        raise ActiveRecord::ConnectionFailed, "connection dropped"
      end
    end

    dropped = false
    error = assert_raises(ActiveRecord::ConnectionFailed) do
      @connection.send(:with_raw_connection, allow_retry: true) do
        unless dropped
          dropped = true
          raise ActiveRecord::ConnectionFailed, "connection dropped"
        end
      end
    end

    assert_equal "connection dropped", error.message
    assert_equal @connection.connection_retries + 1, configures
    assert_not_predicate @connection, :connected?
  end
end
