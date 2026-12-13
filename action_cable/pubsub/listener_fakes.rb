# frozen_string_literal: true

# Stand-ins for Redis that the tests of this directory share, after the ones
# of ListenerReconnection in actioncable/test/subscription_adapter/redis_test.rb.
# The listener's thread advances only when the test gives it an event.
require "test_helper"
require "action_cable/subscription_adapter/redis"

module ListenerFakes
  class PubSub
    attr_reader :commands, :idle

    def initialize(events)
      @events = events
      @commands = Concurrent::Array.new
      @idle = Queue.new
    end

    def call(*command)
      @commands << command
    end

    # RedisClient::PubSub#close closes the socket, and the read raises
    def close
      @events << :drop
    end

    # says that the listener waits for an event, and then waits for one
    def next_event(_timeout)
      @idle << true
      event = @events.pop
      raise RedisClient::ConnectionError, "connection dropped" if event == :drop
      event
    end
  end

  class Connection
    def initialize(pubsub)
      @pubsub = pubsub
    end

    attr_reader :pubsub
  end

  class Adapter
    # with a gate, the listener's thread connects only once the test says so
    def initialize(connection, gate: nil)
      @connection = connection
      @gate = gate
    end

    def redis_connection_for_subscriptions
      @gate&.pop
      @connection
    end

    def logger
      nil
    end
  end

  class InlineExecutor
    def post(task = nil, &block)
      (task || block).call
    end
  end

  def build_listener(config = {}, gate: nil)
    @events = Queue.new
    @pubsub = PubSub.new(@events)
    @listener = ActionCable::SubscriptionAdapter::Redis::Listener.new(
      Adapter.new(Connection.new(@pubsub), gate: gate), config, InlineExecutor.new
    )
  end

  def listener_thread
    @listener.instance_variable_get(:@thread)
  end

  def wait_until(message)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until yield
      raise message if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.005
    end
  end

  def subscribes_to(channel)
    @pubsub.commands.count(["subscribe", channel])
  end
end
