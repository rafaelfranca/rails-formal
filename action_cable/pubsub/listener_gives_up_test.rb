# frozen_string_literal: true

# Replays rails/rails#59043 against a real Redis server: StaysListening in
# before_59043_gives_up.cfg (formerly gives_up), and Listening in
# before_59043.cfg (formerly restart_forgets_channels), after the script of
# the PR's review. Copy into actioncable/test/subscription_adapter/ and run
# with a Redis server that nothing else uses:
#
#   cd actioncable && REDIS_URL=redis://127.0.0.1:6379/1 bin/test test/subscription_adapter/listener_gives_up_test.rb
#
# With reconnect_attempts: 0, killing the connection exhausts the schedule.
# The listener must keep retrying and restore both existing and new channels.
# Both tests pass on 66c520b0966 and 00014aad7de, and fail on 81294c50497.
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

    @client_before_drop = @rx.send(:listener).instance_variable_get(:@subscribed_client)
    @redis.call("CLIENT", "KILL", "TYPE", "pubsub")
    assert_equal "PONG", @redis.call("PING")
  end

  teardown do
    @rx.send(:listener).instance_variable_get(:@thread)&.kill
    @tx.shutdown
  end

  test "the listener keeps retrying and restores an existing channel and its second subscriber" do
    second = subscribe("existing")

    assert second[:confirmed].wait(3), "the channel has subscribers, so add_subscriber confirms at once"
    assert_equal "after", broadcast_until_received(second[:queue], "existing")
    assert_equal "after", @existing[:queue].pop(timeout: 3)
    assert_predicate @rx.send(:listener).instance_variable_get(:@thread), :alive?
  end

  test "a new channel works after the drop and the existing channel is subscribed again" do
    # On the parent the listener gives up; wait for that before the new
    # channel, so this also checks whether restarting forgets the old one.
    # With #59043 it reconnects instead, after its first 0.8-1.2s backoff.
    listener = @rx.send(:listener)
    wait_for(message: "the listener neither reconnected nor stopped", timeout: 10) do
      client = listener.instance_variable_get(:@subscribed_client)
      !listener.instance_variable_get(:@thread).alive? || (client && client != @client_before_drop)
    end

    other = subscribe("other")
    assert other[:confirmed].wait(10)
    assert_equal "after", broadcast_until_received(other[:queue], "other")
    assert_equal "after", broadcast_until_received(@existing[:queue], "existing")
  end

  private
    def broadcast_until_received(queue, channel)
      # After the configured schedule, retries wait 1, 2, 4... seconds with
      # +/-20% jitter. Allow more than the first two waits, not just 2s.
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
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
