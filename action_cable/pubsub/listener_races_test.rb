# frozen_string_literal: true

# Replays on the real Redis::Listener the traces TLC finds for Listening in
# when_connected_race.cfg and for Confirmed in callbacks_race.cfg. Copy this
# file and listener_fakes.rb into actioncable/test/subscription_adapter/ of a
# rails/rails checkout and run:
#
#   cd actioncable && bin/test test/subscription_adapter/listener_races_test.rb
#
# Listener#listen writes @subscribed_client and empties @when_connected, and
# shifts and deletes from @subscribe_callbacks, without @subscription_lock,
# which add_channel and remove_channel hold for the same variables.
#
# The assertions describe what happens today, on 799ca3a1988.
require_relative "listener_fakes"

class ListenerRacesTest < ActionCable::TestCase
  include ListenerFakes

  teardown { listener_thread&.kill }

  test "a channel added while the listener connects is never subscribed in Redis" do
    connect = Queue.new
    build_listener(gate: connect)

    # stop add_channel between its read of @subscribed_client and its
    # `@when_connected << block`
    read_nil, append = Queue.new, Queue.new
    pending = @listener.instance_variable_get(:@when_connected)
    pending.define_singleton_method(:<<) do |block|
      read_nil << true
      append.pop
      super(block)
    end

    confirmed = Concurrent::Event.new
    adding = Thread.new { @listener.add_subscriber("a", ->(_message) { }, -> { confirmed.set }) }
    read_nil.pop

    # the listener connects, sets @subscribed_client, finds @when_connected
    # empty and waits for events
    connect << true
    @pubsub.idle.pop

    append << true
    adding.join

    assert_equal [["subscribe", "_action_cable_internal"]], @pubsub.commands
    assert_equal 1, pending.size, "the SUBSCRIBE waits in @when_connected"

    # nothing empties @when_connected until the connection drops: a later
    # channel is sent at once, and "a" still is not
    @listener.add_subscriber("b", ->(_message) { }, nil)
    assert_equal 1, subscribes_to("b")
    assert_equal 0, subscribes_to("a")
    assert_not confirmed.set?
    assert @listener.instance_variable_get(:@subscribers).key?("a"), "and add_subscriber has it as subscribed"
  end

  test "a confirmation added while the listener deletes the channel's callbacks is lost" do
    connect = Queue.new
    build_listener(gate: connect)

    first, second = Concurrent::Event.new, Concurrent::Event.new
    removed, added = ->(_message) { }, ->(_message) { }
    @listener.add_subscriber("a", removed, -> { first.set })
    connect << true
    @pubsub.idle.pop
    assert_equal 1, subscribes_to("a")

    # stop the listener between `callbacks.empty?` and
    # `@subscribe_callbacks.delete(chan)`
    deleting, delete = Queue.new, Queue.new
    callbacks = @listener.instance_variable_get(:@subscribe_callbacks)
    callbacks.define_singleton_method(:delete) do |channel|
      deleting << true
      delete.pop
      super(channel)
    end

    @events << ["subscribe", "a", 1]
    deleting.pop
    assert first.set?

    # the last subscriber leaves and another one comes: add_channel adds its
    # callback to the array the listener is about to delete
    @listener.remove_subscriber("a", removed)
    @listener.add_subscriber("a", added, -> { second.set })
    assert_equal 2, subscribes_to("a")

    # let it delete, and then handle the acknowledgement of the second SUBSCRIBE
    delete << true
    delete << true
    @events << ["subscribe", "a", 1]
    @pubsub.idle.pop
    @pubsub.idle.pop

    assert_not second.set?, "the acknowledgement of the second SUBSCRIBE found no callback"
    assert_empty callbacks
  end
end
