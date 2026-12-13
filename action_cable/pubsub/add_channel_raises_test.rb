# frozen_string_literal: true

# What an add_channel that raises leaves behind, which rails/rails#60480 is
# open for: the configurations add_channel_raises, fix_60480_timeout and
# fix_60480_after. Stand-ins for Redis. Copy this file and listener_fakes.rb
# into actioncable/test/subscription_adapter/ and run:
#
#   cd actioncable && bin/test test/subscription_adapter/add_channel_raises_test.rb
#
# On c7c03a3c608 the first two fail and the third passes. With #60480 applied
# (916be9b77f5) the first passes and the other two fail. With the rescue of
# #60480 closing the client too, or letting a TimeoutError out once it has
# taken the callback back, the first two pass.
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

  # add_channel_raises: the first subscriber stays in @subscribers, so the
  # second one is confirmed without the channel ever being added
  test "the next subscriber adds a channel whose add_channel raised" do
    map = FailingMap.new
    assert_raises(RuntimeError) { map.add_subscriber("a", ->(_message) { }, nil) }

    confirmed = false
    map.add_subscriber("a", ->(_message) { }, -> { confirmed = true })

    assert_equal ["a", "a"], map.added, "calls of add_channel"
    assert confirmed
  end

  # fix_60480_timeout: a SUBSCRIBE whose write times out leaves the connection
  # open, so the listener's read does not raise and it never subscribes again.
  # Redis is never sent the channel: its first subscriber is never confirmed,
  # and the next one is, at once. Whether the first is confirmed in the end
  # is the choice of a design: the one that closes the client has it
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

  # fix_60480_after: add_channel raises once Redis was sent the SUBSCRIBE. The
  # callback stays in @subscribe_callbacks, and the acknowledgement confirms a
  # subscriber that #60480 has taken out of @subscribers
  test "a subscriber that is confirmed is sent the broadcasts of its channel" do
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
    wait_until("the listener did not read the message") { @events.empty? && @pubsub.idle.size >= 2 }

    assert_equal ["hello"], received if confirmed
  end
end
