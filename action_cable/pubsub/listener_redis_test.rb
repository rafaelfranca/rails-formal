# frozen_string_literal: true

# Checks rails/rails#60422 against a real Redis server with the server's
# own executor: shutdowns during connect/reconnect, dropped connections and
# concurrent subscription changes. Copy into actioncable/test/subscription_adapter/
# and run with a Redis server that nothing else uses:
#
#   cd actioncable && REDIS_URL=redis://127.0.0.1:6379/1 bin/test test/subscription_adapter/listener_redis_test.rb
#
# All five tests pass on 00014aad7de (three runs), and also on 0393f0a41c1.
# rails/rails#59043 already ends a shutdown during backoff; these runs do
# not force #60422's narrow windows. listener_races_test.rb and
# listener_shutdown_test.rb hold those windows and fail on 0393f0a41c1.
require "test_helper"
require "action_cable/subscription_adapter/redis"
require "active_support/core_ext/hash/indifferent_access"

class ListenerRedisTest < ActionCable::TestCase
  URL = ENV.fetch("REDIS_URL")

  setup do
    @adapters = []
    @tx = build_adapter
    @redis = RedisClient.new(url: URL)
  end

  teardown do
    @adapters.each do |adapter|
      listener = adapter.instance_variable_get(:@listener)
      listener&.instance_variable_get(:@thread)&.kill
    end
    @tx.shutdown
  end

  test "a shutdown while the listener waits to reconnect returns once it has slept" do
    rx = build_adapter(reconnect_attempts: [1])
    assert subscribe(rx, "a")[:confirmed].wait(3)
    thread = thread_of(rx)

    kill_listeners
    wait_for("the listener did not reset") { rx.send(:listener).instance_variable_get(:@subscribed_client).nil? }

    started = now
    Timeout.timeout(5) { rx.shutdown }
    assert_operator now - started, :<, 3
    assert_not_predicate thread, :alive?
    assert_nil thread.value
  end

  test "a shutdown at any moment after the first subscribe returns and ends the thread" do
    40.times do |i|
      rx = build_adapter
      subscribe(rx, "a")
      sleep(i * 0.0005)
      thread = thread_of(rx)
      Timeout.timeout(5) { rx.shutdown }
      assert_not_predicate thread, :alive? if thread
    end
  end

  test "a shutdown as the connection is killed returns" do
    20.times do |i|
      rx = build_adapter(reconnect_attempts: [0.05, 0.05])
      assert subscribe(rx, "a")[:confirmed].wait(3)
      thread = thread_of(rx)
      killer = Thread.new { sleep(i * 0.0005); kill_listeners }
      Timeout.timeout(5) { rx.shutdown }
      killer.join
      assert_not_predicate thread, :alive?
    end
  end

  test "channels added and removed while the listener reconnects are subscribed, and confirmed once Redis answers" do
    rx = build_adapter(reconnect_attempts: [0.3, 0.3, 0.3])
    stays = subscribe(rx, "stays")
    leaves = subscribe(rx, "leaves")
    assert stays[:confirmed].wait(3)
    assert leaves[:confirmed].wait(3)

    kill_listeners
    wait_for("the listener did not reset") { rx.send(:listener).instance_variable_get(:@subscribed_client).nil? }
    rx.unsubscribe("leaves", leaves[:callback])
    added = subscribe(rx, "added")

    assert added[:confirmed].wait(3)
    assert_equal "after", broadcast_until_received(added[:queue], "added")
    assert_equal "after", broadcast_until_received(stays[:queue], "stays")

    again = subscribe(rx, "leaves")
    assert again[:confirmed].wait(3), "the callback of the subscriber that left did not take this acknowledgement"
    assert_equal "after", broadcast_until_received(again[:queue], "leaves")
    assert_nil leaves[:queue].pop(timeout: 0.2)
  end

  test "subscribers that come and go while the connection is killed all end up subscribed and confirmed" do
    rx = build_adapter(reconnect_attempts: [0.01] * 200)
    stop = false
    killer = Thread.new { until stop; sleep 0.05; kill_listeners; end }

    kept = Concurrent::Array.new
    workers = 6.times.map do |w|
      Thread.new do
        60.times do |i|
          channel = "c#{(w + i) % 4}"
          subscription = subscribe(rx, channel).merge(channel: channel)
          if i % 3 == 0
            kept << subscription
          else
            rx.unsubscribe(channel, subscription[:callback])
          end
        end
      end
    end
    assert workers.all? { |worker| worker.join(30) }, "no subscribe or unsubscribe waits forever"
    stop = true
    killer.join

    kept.each do |subscription|
      assert subscription[:confirmed].wait(5), "a subscription to #{subscription[:channel]} was not confirmed"
      assert_equal "after", broadcast_until_received(subscription[:queue], subscription[:channel])
    end

    thread = thread_of(rx)
    Timeout.timeout(5) { rx.shutdown }
    assert_not_predicate thread, :alive?
  end

  private
    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def kill_listeners
      @redis.call("CLIENT", "KILL", "TYPE", "pubsub")
    end

    def thread_of(adapter)
      adapter.send(:listener).instance_variable_get(:@thread)
    end

    def wait_for(message)
      deadline = now + 3
      until yield
        raise message if now > deadline
        sleep 0.005
      end
    end

    def broadcast_until_received(queue, channel)
      deadline = now + 3
      while now < deadline
        @tx.broadcast(channel, "after")
        received = queue.pop(timeout: 0.2)
        return received if received
      end
    end

    def build_adapter(**options)
      server = ActionCable::Server::Base.new
      server.config.cable = { adapter: "redis", url: URL, **options }.with_indifferent_access
      server.config.logger = Logger.new(nil)
      server.config.pubsub_adapter.new(server).tap { |adapter| @adapters << adapter }
    end

    def subscribe(adapter, channel)
      queue = Queue.new
      confirmed = Concurrent::Event.new
      callback = ->(message) { queue << message }
      adapter.subscribe(channel, callback, -> { confirmed.set })
      { queue: queue, confirmed: confirmed, callback: callback }
    end
end
