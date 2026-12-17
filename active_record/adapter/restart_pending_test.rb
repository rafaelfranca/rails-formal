# frozen_string_literal: true

# restart_double_begin.cfg, TxAgreement. Run on SQLite as in restart_reconnect_test.rb.
# The ROLLBACK reconnects and neither attempt at restoring the BEGIN
# succeeds. A restart must not send a BEGIN of its own as well as the
# one the next reconnect resumes. Passes on #60655 (d3b65de9600); fails
# on its first parent 8fc27e1a5a2 with InstrumentationNotStartedError.
require "cases/helper"

class RestartPendingTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  test "a restart whose ROLLBACK exhausted the restore retries begins only once" do
    skip "requires SQLite’s retry of ROLLBACK" unless ActiveRecord::Base.connection_pool.db_config.adapter == "sqlite3"

    connection = ActiveRecord::Base.connection_pool.send(:new_connection)
    connection.define_singleton_method(:backoff) { |_| }
    begins = 0
    connection.transaction do
      connection.materialize_transactions
      connection.transaction(requires_new: true) do
        failures = 0
        connection.define_singleton_method(:perform_query) do |raw, intent|
          sql = intent.processed_sql
          if sql.start_with?("ROLLBACK", "BEGIN") && failures < 3
            failures += 1
            raise ActiveRecord::ConnectionFailed, "dropped"
          end
          begins += 1 if sql.start_with?("BEGIN")
          super(raw, intent)
        end
        raise ActiveRecord::Rollback
      end
      assert_equal 1, connection.select_value("SELECT 1")
      assert_equal 1, begins
      raise ActiveRecord::Rollback
    end
  ensure
    connection&.disconnect!
  end
end
