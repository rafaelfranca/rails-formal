# frozen_string_literal: true

# What the tests of active_record/interrupt share: pools on a real PostgreSQL
# server, named by libpq's environment (PGDATABASE, and PGHOST, PGUSER), a
# query abandoned by an exception that is not a StandardError, and what the
# server says about its backends in pg_stat_activity.
#
# Give them a server of their own, one nothing else uses: they drop and
# create the table rf_rows, terminate the backends of their own connections,
# and stalled_server_test.rb stops the whole server with SIGSTOP for a moment.
require "cases/helper"
require "timeout"
require "pg"

module InterruptedQueryHelper
  # Stands in for Timeout::ExitException, or a fiber scheduler's cancel
  class Interrupted < Exception; end

  APP = "rails-formal-interrupt-#{Process.pid}"

  def setup
    super
    @pools = []
    @admin = PG.connect(dbname: ENV.fetch("PGDATABASE"))
    @admin.exec("DROP TABLE IF EXISTS rf_rows; CREATE TABLE rf_rows (id integer PRIMARY KEY, note text)")
  end

  def teardown
    @pools.each { |pool| pool.disconnect! rescue nil }
    @admin.exec("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = '#{APP}'")
    wait_until("the backends never ended") { backends.empty? }
    @admin.close
    super
  end

  def new_pool(**options)
    config = { adapter: "postgresql", database: ENV.fetch("PGDATABASE"), application_name: APP,
               reaping_frequency: nil, checkout_timeout: 2 }.merge(options)
    hash_config = ActiveRecord::DatabaseConfigurations::HashConfig.new("test", "interrupt", config)
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, hash_config, :writing, :default)
    ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config).tap { |pool| @pools << pool }
  end

  # the backends of the pools' connections: [pid, state, query]
  def backends(where = "true")
    @admin.exec(<<~SQL).values
      SELECT pid, state, query FROM pg_stat_activity
      WHERE application_name = '#{APP}' AND backend_type = 'client backend' AND #{where}
    SQL
  end

  def wait_until(message = "timed out", timeout: 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      flunk message if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.01
    end
  end

  def elapsed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  # Runs the block in a thread and raises Interrupted in it once the server
  # runs a query that matches +running+. Returns what the block returned, or
  # :interrupted when the exception left it.
  def interrupt_when_running(running)
    thread = Thread.new do
      Thread.current.report_on_exception = false
      yield
    rescue Interrupted
      :interrupted
    end
    wait_until("the query never started") { !thread.alive? || backends("state = 'active' AND query LIKE '%#{running}%'").any? }
    thread.raise(Interrupted) if thread.alive?
    thread.value
  end

  # A connection of +pool+ goes back to it while the server still runs its
  # query, as rails/rails#60066 has it. Returns the pid of that backend.
  def abandon_query(pool, seconds: 3)
    pid = Queue.new
    thread = Thread.new do
      Thread.current.report_on_exception = false
      pool.with_connection do |connection|
        pid << connection.select_value("SELECT pg_backend_pid()")
        connection.execute("SELECT pg_sleep(#{seconds})")
      end
    rescue Interrupted
      :interrupted
    end
    pid = pid.pop
    wait_until("the query never started") { backends("pid = #{pid} AND state = 'active' AND query LIKE '%pg_sleep%'").any? }
    thread.raise(Interrupted)
    assert_equal :interrupted, thread.value
    pid
  end
end
