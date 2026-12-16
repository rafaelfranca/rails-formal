# frozen_string_literal: true

require "cases/helper"

# What the tests of this directory share: a method of the adapter wrapped for
# the length of a test, and the executor's queue held back or drained.
module LoadAsyncHelper
  def setup
    super
    @connection = ActiveRecord::Base.lease_connection
    @connection.select_value("SELECT 1")
    @main = Thread.current
    @restore = []
  end

  def teardown
    @restore.reverse_each(&:call)
    super
  end

  private
    # Replaces +name+ on the adapter's class; the block gets the original,
    # bound to the connection, then the arguments.
    def wrap(name, visibility = :public, &block)
      klass = @connection.class
      defined_here = klass.instance_methods(false).include?(name) || klass.private_instance_methods(false).include?(name)
      original = klass.instance_method(name)
      klass.silence_redefinition_of_method(name)
      klass.send(:define_method, name) { |*args, **options| instance_exec(original.bind(self), *args, **options, &block) }
      klass.send(visibility, name)
      @restore << -> {
        klass.silence_redefinition_of_method(name)
        if defined_here
          klass.send(:define_method, name, original)
          klass.send(visibility, name)
        else
          klass.send(:remove_method, name)
        end
      }
    end

    # The threads that sent a query whose SQL includes +marker+.
    def record_queries(marker)
      sent = Concurrent::Array.new
      main = @main
      wrap(:perform_query, :private) do |original, raw_connection, intent|
        sent << (Thread.current == main ? :reader : :executor) if intent.processed_sql.include?(marker)
        original.call(raw_connection, intent)
      end
      sent
    end

    # Schedules +sql+ without giving it to the executor, as when its threads
    # are all busy. Returns the future and its intent.
    def schedule_held_back(sql, connection = @connection)
      pool = connection.pool
      pool.define_singleton_method(:schedule_query) { |_| }
      future = connection.select_all(sql, async: true)
      [future, future.instance_variable_get(:@intent)]
    ensure
      pool.singleton_class.send(:remove_method, :schedule_query)
    end

    def wait_for_executor
      executor = @connection.pool.async_executor
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until executor.scheduled_task_count <= executor.completed_task_count
        flunk "the executor did not finish in 5 seconds" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.001
      end
    end

    def wait_until(message)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until yield
        flunk "#{message}: not within 5 seconds" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.001
      end
    end
end
