# frozen_string_literal: true

# An add_channel that raises, which rails/rails#60480 fixed (6b44454ea38): the
# configurations before_60480, by two routes, and raises_after. Stand-ins
# for Redis. Copy this file and listener_fakes.rb into
# actioncable/test/subscription_adapter/ and run:
#
#   cd actioncable && bin/test test/subscription_adapter/add_channel_raises_test.rb
#
# The first two replay the fix: they pass on 6b44454ea38 and fail on its first
# parent, b4eacc76e43. The third states what the code does with an add_channel
# that raises once Redis was sent the SUBSCRIBE, which #60480 leaves: it passes
# on 6b44454ea38 and fails on b4eacc76e43, where that subscriber stayed.
require_relative "listener_fakes"

class AddChannelRaisesTest < ActionCable::TestCase
  include ListenerFakes

  class FailingMap < ActionCable::SubscriptionAdapter::SubscriberMap
    attr_reader :added

    def initialize
      super
      @added = []
    end

    def add_channel(channel, on_success)
      @added << channel
      raise "could not add the channel" if @added.size == 1
      super
    end
  end

  # the server's thread pool drops what a task raises
  class DroppingExecutor < InlineExecutor
    def post(task = nil, &block)
      super
    rescue StandardError
    end
  end

  teardown { listener_thread&.kill }

  # before_60480: the first subscriber stayed in @subscribers, so the second
  # one was confirmed without the channel ever being added
  test "the next subscriber adds a channel whose add_channel raised" do
    map = FailingMap.new
    assert_raises(RuntimeError) { map.add_subscriber("a", ->(_message) { }, nil) }

    confirmed = false
    map.add_subscriber("a", ->(_message) { }, -> { confirmed = true })

    assert_equal ["a", "a"], map.added, "calls of add_channel"
    assert confirmed
  end

  # before_60480 by its second route: a SUBSCRIBE whose write times out
  # leaves the connection open, so the listener's read does not raise and it
  # never subscribes again. Redis was never sent the channel: its first subscriber
  # was never confirmed, and the next one was, at once. Since #60480 the
  # rescue takes the first one's callback back and lets the timeout out, so
  # the map forgets it and the next one adds the channel. Whether the first
  # is confirmed in the end is the choice of a design: the one that closes
  # the client has it
  test "a subscriber of a channel whose SUBSCRIBE timed out is confirmed once Redis has the channel" do
    build_listener
    @listener.instance_variable_set(:@executor, DroppingExecutor.new)
    @listener.add_subscriber("other", ->(_message) { }, nil)
    assert @pubsub.idle.pop(timeout: 2)

    failed = false
    @pubsub.define_singleton_method(:call) do |*command|
      if command == ["subscribe", "a"] && !failed
        failed = true
        raise RedisClient::WriteTimeoutError, "Waited 1 seconds"
      end
      super(*command)
    end
    sent = -> { @pubsub.commands.any? { |name, *channels| name == "subscribe" && channels.include?("a") } }

    confirmed = []
    received = []
    @listener.add_subscriber("a", ->(message) { received << [:first, message] }, -> { confirmed << :first })
    @listener.add_subscriber("a", ->(message) { received << [:second, message] }, -> { confirmed << :second })

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
    sleep 0.01 until sent.call || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert sent.call, "Redis was never sent a SUBSCRIBE for the channel"

    @events << ["subscribe", "a", 2]
    @events << ["message", "a", "hello"]
    # the listener takes this one only once it has handled the broadcast
    @events << ["message", "no subscriber", "end"]
    wait_until("the listener did not handle the events") { @events.empty? }
    assert_includes confirmed, :second
    assert_equal confirmed.sort, received.map(&:first).sort, "the confirmed subscribers are the ones sent the broadcast"
  end

  # raises_after: add_channel raises once Redis was sent the SUBSCRIBE, which
  # no code path does. The map forgets the subscriber and the callback stays
  # in @subscribe_callbacks, so the acknowledgement confirms a subscriber that
  # is sent no broadcast. Before #60480 the subscriber stayed in @subscribers
  # and was sent them
  test "a subscriber whose add_channel raised once Redis had the channel is confirmed and sent no broadcast" do
    build_listener
    @listener.instance_variable_set(:@executor, DroppingExecutor.new)
    @listener.add_subscriber("other", ->(_message) { }, nil)
    assert @pubsub.idle.pop(timeout: 2)

    @pubsub.define_singleton_method(:call) do |*command|
      super(*command)
      raise "raised after the write" if command == ["subscribe", "a"]
    end

    confirmed = false
    received = []
    @listener.add_subscriber("a", ->(message) { received << message }, -> { confirmed = true })
    @events << ["subscribe", "a", 2]
    @events << ["message", "a", "hello"]
    # the listener takes this one only once it has handled the broadcast
    @events << ["message", "no subscriber", "end"]
    wait_until("the listener did not handle the events") { @events.empty? }

    assert confirmed
    assert_empty received
  end
end
