# frozen_string_literal: true

# A subscriber runs while reconnect! has the transactions set aside.
# Run by itself on PostgreSQL. Copy to activerecord/test/cases/ and run:
#   PGDATABASE=activerecord_unittest bin/test test/cases/configure_subscriber_test.rb
# The last assertion fails on f45ac39814e (lazy fixture) as well as
# e677d4263aa (eager fixture). It is not a regression of #60684.
require "cases/helper"

class ConfigureSubscriberTest < ActiveRecord::TestCase
  def before_setup
    ActiveRecord::Base.establish_connection(adapter: "postgresql", database: ENV.fetch("PGDATABASE"))
    ActiveRecord::Base.with_connection do |connection|
      connection.create_table(:configure_writes) { |t| t.integer :n }
      @created = true
    end
    super
  end

  def test_a_subscribers_write_on_reconnect_is_rolled_back_with_the_test
    connection = ActiveRecord::Base.lease_connection
    written = false
    insert = lambda do |event|
      next if written || !event.payload[:connection].equal?(connection)
      next unless event.payload[:sql].start_with?("SET SESSION")

      written = true
      connection.execute("INSERT INTO configure_writes (n) VALUES (1)")
    end
    ActiveSupport::Notifications.subscribed(insert, "sql.active_record") do
      connection.reconnect!(restore_transactions: true)
    end
    assert written
  end

  def after_teardown
    super
    return unless @created

    ActiveRecord::Base.with_connection do |connection|
      assert_equal 0, connection.select_value("SELECT COUNT(*) FROM configure_writes")
    ensure
      connection.drop_table(:configure_writes)
    end
  end
end
