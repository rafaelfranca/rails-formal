# frozen_string_literal: true

# Replays rails/rails#60422 on the real Redis::Listener, with stand-ins for
# Redis: before_60422_when_connected (a channel added during connect),
# before_60422_when_connected_unsubscribe and before_60422_sentinel (a channel
# removed before the internal subscription), and before_60422_callbacks (a
# confirmation added during an acknowledgement). Copy this file and
# listener_fakes.rb into actioncable/test/subscription_adapter/ and run:
#
#   cd actioncable && bin/test test/subscription_adapter/listener_races_test.rb
#
# Each test passes on 00014aad7de and fails on its parent, 0393f0a41c1.
require_relative "listener_fakes"

class ListenerRacesTest < ActionCable::TestCase
  include ListenerFakes

  teardown { listener_thread&.kill }

  test "a channel added while the listener connects is subscribed" do
    connect = Queue.new
    build_listener(gate: connect)

    read_nil, append = Queue.new, Queue.new
    pending = @listener.instance_variable_get(:@when_connected)
    pending.define_singleton_method(:<<) do |block|
      read_nil << true
      append.pop
      super(block)
    end

    adding = Thread.new { @listener.add_subscriber("a", ->(_message) { }, nil) }
    assert read_nil.pop(timeout: 2)

    # the listener connects, and waits for the lock add_channel holds
    connect << true
    sleep 0.2
    assert_empty @pubsub.commands
    assert_empty @pubsub.idle

    append << true
    assert adding.join(2), "add_subscriber returned"
    assert @pubsub.idle.pop(timeout: 2)
    assert_equal [["subscribe", "_action_cable_internal"], ["subscribe", "a"]], @pubsub.commands
  ensure
    adding&.kill
  end

  test "no channel is removed before the listener's internal subscription" do
    connect = Queue.new
    build_listener(gate: connect)

    at_sentinel, go = Queue.new, Queue.new
    @pubsub.define_singleton_method(:call) do |*command|
      if command == ["subscribe", "_action_cable_internal"]
        at_sentinel << true
        go.pop
      end
      super(*command)
    end

    first, second = ->(_message) { }, ->(_message) { }
    @listener.add_subscriber("a", first, nil)
    connect << true
    assert at_sentinel.pop(timeout: 2)
    changing = Thread.new do
      @listener.remove_subscriber("a", first)
      @listener.add_subscriber("b", second, nil)
    end
    assert_nil changing.join(0.2), "remove_subscriber waits for the listener"
    assert_empty @pubsub.commands

    go << true
    assert changing.join(2), "subscriber changes returned"
    assert_equal [["subscribe", "_action_cable_internal"], ["subscribe", "a"], ["unsubscribe", "a"], ["subscribe", "b"]], @pubsub.commands
  ensure
    changing&.kill
  end

  test "a confirmation added while the listener handles an acknowledgement is kept" do
    connect = Queue.new
    build_listener(gate: connect)

    first, second = Concurrent::Event.new, Concurrent::Event.new
    removed, added = ->(_message) { }, ->(_message) { }
    @listener.add_subscriber("a", removed, -> { first.set })
    connect << true
    assert @pubsub.idle.pop(timeout: 2)

    deleting, delete = Queue.new, Queue.new
    callbacks = @listener.instance_variable_get(:@subscribe_callbacks)
    callbacks.define_singleton_method(:delete) do |channel|
      deleting << true
      delete.pop
      super(channel)
    end

    @events << ["subscribe", "a", 1]
    assert deleting.pop(timeout: 2)

    changing = Thread.new do
      @listener.remove_subscriber("a", removed)
      @listener.add_subscriber("a", added, -> { second.set })
    end
    assert_nil changing.join(0.2), "add_channel waits for the listener"

    delete << true
    assert changing.join(2), "subscriber changes returned"
    assert first.set?
    assert @pubsub.idle.pop(timeout: 2)
    delete << true
    @events << ["subscribe", "a", 1]
    assert @pubsub.idle.pop(timeout: 2)

    assert second.set?
  ensure
    changing&.kill
  end
end
