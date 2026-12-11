# frozen_string_literal: true

# What the designs of "Listener fixes: designs checked" (README.md) do in the
# places where listener_races_test.rb and listener_shutdown_test.rb show a
# hazard, and where stale_confirmation_test.rb showed one before #59023. It
# passes on 81294c50497 with #59043 and listener_fixes.diff applied. Without
# the diff each test fails but the last, which #59023 passes.
require_relative "listener_fakes"

class ListenerFixesTest < ActionCable::TestCase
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
    read_nil.pop

    # the listener connects, and waits for the lock add_channel holds
    connect << true
    sleep 0.2
    assert_empty @pubsub.commands
    assert_empty @pubsub.idle

    append << true
    adding.join
    @pubsub.idle.pop
    assert_equal [["subscribe", "_action_cable_internal"], ["subscribe", "a"]], @pubsub.commands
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
    at_sentinel.pop
    changing = Thread.new do
      @listener.remove_subscriber("a", first)
      @listener.add_subscriber("b", second, nil)
    end
    assert_nil changing.join(0.2), "remove_subscriber waits for the listener"
    assert_empty @pubsub.commands

    go << true
    changing.join
    assert_equal [["subscribe", "_action_cable_internal"], ["subscribe", "a"], ["unsubscribe", "a"], ["subscribe", "b"]], @pubsub.commands
  end

  test "a confirmation added while the listener handles an acknowledgement is kept" do
    connect = Queue.new
    build_listener(gate: connect)

    first, second = Concurrent::Event.new, Concurrent::Event.new
    removed, added = ->(_message) { }, ->(_message) { }
    @listener.add_subscriber("a", removed, -> { first.set })
    connect << true
    @pubsub.idle.pop

    deleting, delete = Queue.new, Queue.new
    callbacks = @listener.instance_variable_get(:@subscribe_callbacks)
    callbacks.define_singleton_method(:delete) do |channel|
      deleting << true
      delete.pop
      super(channel)
    end

    @events << ["subscribe", "a", 1]
    deleting.pop

    changing = Thread.new do
      @listener.remove_subscriber("a", removed)
      @listener.add_subscriber("a", added, -> { second.set })
    end
    assert_nil changing.join(0.2), "add_channel waits for the listener"

    delete << true
    changing.join
    assert first.set?
    @pubsub.idle.pop
    delete << true
    @events << ["subscribe", "a", 1]
    @pubsub.idle.pop

    assert second.set?
  end

  test "a shutdown while the listener waits to reconnect ends its thread" do
    build_listener({ reconnect_attempts: [0.5] })
    @listener.add_subscriber("a", ->(_message) { }, nil)
    @pubsub.idle.pop

    @events << :drop
    wait_until("the listener did not reset") { @listener.instance_variable_get(:@subscribed_client).nil? }

    thread = listener_thread
    @listener.shutdown
    assert_not_predicate thread, :alive?
    assert_nil thread.value
    assert_equal 1, subscribes_to("a")
  end

  test "a shutdown while the listener connects waits for it, and ends its thread" do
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

    @listener.add_subscriber("a", ->(_message) { }, nil)
    connect << true
    at_sentinel.pop

    thread = listener_thread
    stopping = Thread.new { @listener.shutdown }
    assert_nil stopping.join(0.2), "shutdown waits for the listener"
    assert_empty @pubsub.commands

    go << true
    wait_until("shutdown did not send UNSUBSCRIBE") { @pubsub.commands.include?(["unsubscribe"]) }
    assert_equal [["subscribe", "_action_cable_internal"], ["subscribe", "a"], ["unsubscribe"]], @pubsub.commands
    @events << ["unsubscribe", "a", 0]

    assert stopping.join(2), "shutdown returned"
    assert_not_predicate thread, :alive?
    assert_nil thread.value
  ensure
    stopping&.kill
  end

  test "a shutdown whose UNSUBSCRIBE is lost with the connection returns" do
    build_listener
    @listener.add_subscriber("a", ->(_message) { }, nil)
    @pubsub.idle.pop

    thread = listener_thread
    stopping = Thread.new { @listener.shutdown }
    wait_until("shutdown did not send UNSUBSCRIBE") { @pubsub.commands.include?(["unsubscribe"]) }
    @events << :drop

    assert stopping.join(2), "shutdown returned"
    assert_not_predicate thread, :alive?
    assert_equal 1, subscribes_to("a")
  ensure
    stopping&.kill
  end

  test "a shutdown whose UNSUBSCRIBE raises returns" do
    build_listener
    @listener.add_subscriber("a", ->(_message) { }, nil)
    @pubsub.idle.pop

    @pubsub.define_singleton_method(:call) do |*command|
      raise RedisClient::ConnectionError, "connection dropped" if command == ["unsubscribe"]
      super(*command)
    end

    thread = listener_thread
    stopping = Thread.new { @listener.shutdown }
    @events << :drop
    assert stopping.join(2), "shutdown returned"
    assert_not_predicate thread, :alive?
  ensure
    stopping&.kill
  end

  test "a shutdown whose UNSUBSCRIBE Redis never answers returns when next_event does" do
    build_listener
    @listener.add_subscriber("a", ->(_message) { }, nil)
    @pubsub.idle.pop

    thread = listener_thread
    stopping = Thread.new { @listener.shutdown }
    wait_until("shutdown did not send UNSUBSCRIBE") { @pubsub.commands.include?(["unsubscribe"]) }
    assert_nil stopping.join(0.2), "shutdown waits for the listener"

    # next_event returns nil after its timeout
    @events << nil
    assert stopping.join(2), "shutdown returned"
    assert_not_predicate thread, :alive?
  ensure
    stopping&.kill
  end

  test "the callback of a channel removed while the listener waits to reconnect is dropped" do
    build_listener({ reconnect_attempts: [0.5] })

    first, second = Concurrent::Event.new, Concurrent::Event.new
    removed, added = ->(_message) { }, ->(_message) { }
    @listener.add_subscriber("a", removed, -> { first.set })
    @pubsub.idle.pop

    @events << :drop
    wait_until("the listener did not reset") { @listener.instance_variable_get(:@subscribed_client).nil? }
    @listener.remove_subscriber("a", removed)

    @pubsub.idle.pop
    assert_equal 1, subscribes_to("a")

    @listener.add_subscriber("a", added, -> { second.set })
    @events << ["subscribe", "a", 1]
    @pubsub.idle.pop

    assert_not first.set?
    assert second.set?
  end
end
