# frozen_string_literal: true

# Ruby sequence, not a TLC finding. Run by itself: it replaces Base's pool.
# Copy to activerecord/test/cases/ and run with PostgreSQL, for example:
#   PGDATABASE=activerecord_unittest bin/test test/cases/timezone_reconnect_test.rb
# Passes on e677d4263aa. On #60684 (22a2a9ebee9) fixture teardown raises
# NoMethodError: undefined method 'add_coder' for PG::TypeMapAllStrings.
require "cases/helper"

class TimezoneReconnectTest < ActiveRecord::TestCase
  CONFIG = { adapter: "postgresql", database: ENV.fetch("PGDATABASE") }

  def before_setup
    ActiveRecord::Base.establish_connection(CONFIG)
    # Leave the original adapter as an earlier test using :local could.
    begin
      ActiveRecord.default_timezone = :local
      ActiveRecord::Base.with_connection { |c| c.execute("SELECT 1") }
    ensure
      ActiveRecord.default_timezone = :utc
    end
    super
  end

  def test_connection_in_local_time
    # Disconnect the pinned pool without first issuing a query on it.
    ActiveRecord::Base.establish_connection(CONFIG.merge(default_timezone: "local"))
    assert_equal :local, ActiveRecord::Base.lease_connection.default_timezone
  ensure
    ActiveRecord::Base.establish_connection(CONFIG)
  end
end
