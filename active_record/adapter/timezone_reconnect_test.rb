# frozen_string_literal: true

# Replays #60689 through the lazy fixture teardown of #60684, not a TLC finding.
# Run by itself on PostgreSQL: it replaces Base's pool. Copy to
# activerecord/test/cases/ and run:
#   PGDATABASE=activerecord_unittest bin/test test/cases/timezone_reconnect_test.rb
# Passes at f45ac39814e; undoing the decoder reset makes teardown raise
# NoMethodError: undefined method 'add_coder' for PG::TypeMapAllStrings.
# The eager fixture at #60689's first parent refreshes the decoder before teardown.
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
