# frozen_string_literal: true

# Replays against a real Redis server the traces TLC finds for Listening in
# restart_forgets_channels.cfg and for StaysListening in gives_up.cfg, after
# the script of rails/rails#59043's review. Copy into
# actioncable/test/subscription_adapter/ of a rails/rails checkout and run,
# with a Redis server that nothing else uses:
#
#   cd actioncable && REDIS_URL=redis://127.0.0.1:6379/1 bin/test test/subscription_adapter/listener_gives_up_test.rb
#
# With reconnect_attempts: 0 the listener ends when its connection is killed,
# while Redis stays up.
#
# The assertions describe what happens today, on 799ca3a1988. With the change
# of rails/rails#59043 the last assertion of the second test fails: the
# channel is restored once a new channel restarts the listener. The first
# test passes with it too.
require "test_helper"
require "active_support/core_ext/hash/indifferent_access"

class ListenerGivesUpTest < ActionCable::TestCase
  URL = ENV.fetch("REDIS_URL")

  setup do
    @tx = build_adapter
    @rx = build_adapter(reconnect_attempts: 0)
    @redis = RedisClient.new(url: URL)

    @existing = subscribe("existing")
    assert @existing[:confirmed].wait(3)
    @tx.broadcast("existing", "before")
    assert_equal "before", @existing[:queue].pop(timeout: 3)

    @redis.call("CLIENT", "KILL", "TYPE", "pubsub")
    listener = @rx.send(:listener)
    wait_for(message: "the listener did not give up") { !listener.instance_variable_get(:@thread).alive? }
    assert_equal "PONG", @redis.call("PING")
  end

  teardown do
    @rx.send(:listener).instance_variable_get(:@thread)&.kill
    @tx.shutdown
  end

  test "a listener that gave up stays dead, and still confirms subscribers of the channels it tracks" do
    second = subscribe("existing")

    assert second[:confirmed].wait(3), "the channel has subscribers, so add_subscriber confirms at once"
    assert_nil broadcast_until_received(second[:queue], "existing")
    assert_nil broadcast_until_received(@existing[:queue], "existing")
    assert_not_predicate @rx.send(:listener).instance_variable_get(:@thread), :alive?
  end

  test "a new channel restarts the listener, which does not subscribe to the channels it had" do
    other = subscribe("other")
    assert other[:confirmed].wait(3)
    assert_equal "after", broadcast_until_received(other[:queue], "other")

    assert_nil broadcast_until_received(@existing[:queue], "existing")
  end

  private
    def broadcast_until_received(queue, channel)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        @tx.broadcast(channel, "after")
        received = queue.pop(timeout: 0.2)
        return received if received
      end
    end

    def build_adapter(**options)
      server = ActionCable::Server::Base.new
      server.config.cable = { adapter: "redis", url: URL, **options }.with_indifferent_access
      server.config.logger = Logger.new(nil)
      server.config.pubsub_adapter.new(server)
    end

    def subscribe(channel)
      queue = Queue.new
      confirmed = Concurrent::Event.new
      @rx.subscribe(channel, ->(message) { queue << message }, -> { confirmed.set })
      { queue: queue, confirmed: confirmed }
    end
end
