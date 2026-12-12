# frozen_string_literal: true

# Replays rails/rails#60441 and #60442 through Server#restart, against a real
# Redis server that nothing else uses. Before #60441, a stream_from still
# queued in the "streamer" executor when the server restarts, or one that
# reaches the adapter after it, left a listener thread and a Redis
# subscription behind (before_60441). Before #60442, Server#restart shut the
# executor down before the adapter, and the listener still posted to it
# (before_60442). Copy into actioncable/test/subscription_adapter/ and run:
#
#   cd actioncable && REDIS_URL=redis://127.0.0.1:6379/1 bin/test test/subscription_adapter/server_restart_redis_test.rb
#
# The first two tests pass on 2f43647cb57, the merge of #60441, and fail on
# c3e5b4626f0, its first parent. The third passes on bd3f8d6842d, the merge
# of #60442, and fails on 2f43647cb57, its first parent.
require "test_helper"
require "action_cable/subscription_adapter/redis"
require "active_support/core_ext/hash/indifferent_access"

class ServerRestartRedisTest < ActionCable::TestCase
  URL = ENV.fetch("REDIS_URL")

  setup do
    @redis = RedisClient.new(url: URL)
    @server = ActionCable::Server::Base.new(config: ActionCable::Server::Configuration.new)
    @server.config.cable = { adapter: "redis", url: URL }.with_indifferent_access
    @server.config.logger = Logger.new(nil)
    @server.config.executor_pool_size = 1
  end

  teardown do
    @listener&.instance_variable_get(:@thread)&.kill
  end

  test "a subscribe queued in the executor when the server restarts leaves no listener behind" do
    pubsub = @server.pubsub
    confirmed = Concurrent::Event.new
    pubsub.subscribe("before", ->(_message) { }, -> { confirmed.set })
    assert confirmed.wait(3)
    @listener = pubsub.send(:listener)
    thread = @listener.instance_variable_get(:@thread)

    # the executor's only thread is busy, as with a slow invoke_callback
    busy, release = Concurrent::Event.new, Concurrent::Event.new
    @server.executor.post { busy.set; release.wait(5) }
    assert busy.wait(3)
    pubsub.subscribe("queued", ->(_message) { }, nil)

    Timeout.timeout(5) { @server.restart }
    assert_not_predicate thread, :alive?
    assert_not_same pubsub, @server.pubsub

    # the queued add_subscriber has run once the channel is in @subscribers
    # and @sync is free again
    release.set
    wait_for("the queued add_subscriber did not run") { @listener.instance_variable_get(:@subscribers).key?("queued") }
    @listener.instance_variable_get(:@sync).synchronize { }

    assert_not @listener.instance_variable_get(:@thread).alive?, "a listener of the adapter that was shut down runs"
    assert_equal 0, @redis.call("PUBSUB", "NUMSUB", "queued").last, "Redis has a subscription of that adapter"
  end

  # A channel that streams in the worker pool while the server restarts has
  # the old adapter, whose executor rejects the post: SerializedExecution
  # then runs add_subscriber in the caller
  test "a subscribe to the adapter that was shut down leaves no listener behind" do
    pubsub = @server.pubsub
    confirmed = Concurrent::Event.new
    pubsub.subscribe("before", ->(_message) { }, -> { confirmed.set })
    assert confirmed.wait(3)
    @listener = pubsub.send(:listener)

    Timeout.timeout(5) { @server.restart }
    # the executor rejects the post, so add_subscriber has run when this returns
    pubsub.subscribe("late", ->(_message) { }, nil)
    assert @listener.instance_variable_get(:@subscribers).key?("late")

    assert_not @listener.instance_variable_get(:@thread).alive?, "a listener of the adapter that was shut down runs"
    assert_equal 0, @redis.call("PUBSUB", "NUMSUB", "late").last, "Redis has a subscription of that adapter"
  end

  test "a broadcast the listener reads while the server restarts does not end its thread with an error" do
    pubsub = @server.pubsub
    confirmed = Concurrent::Event.new
    pubsub.subscribe("a", ->(_message) { }, -> { confirmed.set })
    assert confirmed.wait(3)
    @listener = pubsub.send(:listener)
    thread = @listener.instance_variable_get(:@thread)
    # Read the exception through Thread#value rather than having
    # abort_on_exception raise it in the main thread
    thread.abort_on_exception = thread.report_on_exception = false

    handled = Concurrent::Event.new
    @listener.define_singleton_method(:broadcast) do |*args|
      super(*args)
    ensure
      handled.set
    end

    # hold Server#restart once it has shut the executor down, and broadcast:
    # it goes on once the listener has handled the message, or has ended
    # already, as it has when the adapter is shut down first
    redis = @redis
    @server.executor.define_singleton_method(:shutdown) do
      super()
      redis.call("PUBLISH", "a", "hello")
      20.times { break if handled.wait(0.1) || !thread.alive? }
    end

    Timeout.timeout(5) { @server.restart }
    assert thread.join(2)
    assert_nil thread.value
  end

  private
    def wait_for(message)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
      until yield
        raise message if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.005
      end
    end
end
