# frozen_string_literal: true

# Replays rails/rails#60422 on the real Redis::Listener, with stand-ins for
# Redis: before_60422_shutdown_during_reconnect,
# before_60422_shutdown_while_connecting and
# before_60422_shutdown_then_subscribe, plus UNSUBSCRIBE raising or never
# answered. Copy this file and listener_fakes.rb into
# actioncable/test/subscription_adapter/ and run:
#
#   cd actioncable && bin/test test/subscription_adapter/listener_shutdown_test.rb
#
# Each passes on 00014aad7de and fails on its parent, 0393f0a41c1, except the
# lost UNSUBSCRIBE: before_59043_shutdown_after_drop replays #59043 instead.
# That test fails on 81294c50497 and passes on 66c520b0966, 0393f0a41c1 and
# 00014aad7de: retry_connecting? already reads @stopping after the drop.
require_relative "listener_fakes"

class ListenerShutdownTest < ActionCable::TestCase
  include ListenerFakes

  teardown { listener_thread&.kill }

  test "a shutdown while the listener waits to reconnect ends its thread" do
    build_listener({ reconnect_attempts: [0.01] })

    retrying, resume = Queue.new, Queue.new
    @listener.define_singleton_method(:retry_connecting?) do |error|
      result = super(error)
      retrying << result
      resume.pop
      result
    end

    @listener.add_subscriber("a", ->(_message) { }, nil)
    assert @pubsub.idle.pop(timeout: 2)
    thread = listener_thread
    # On the parent, inspect the exception through Thread#value rather than
    # having abort_on_exception raise asynchronously in the main thread.
    thread.abort_on_exception = thread.report_on_exception = false

    @events << :drop
    assert retrying.pop(timeout: 2), "retry_connecting? returned true"

    # Hold precisely after retry_connecting?'s last !@stopping read, before
    # when_connected { resubscribe }. In the parent, shutdown queues its block
    # here, so resubscribe runs behind it and calls a nil client. Merely
    # stopping during the backoff would already pass after #59043.
    stopping = Thread.new { @listener.shutdown }
    lock = @listener.instance_variable_get(:@subscription_lock)
    wait_until("shutdown did not finish its critical section") do
      lock.synchronize { @listener.instance_variable_get(:@stopping) }
    end
    resume << true

    assert stopping.join(2), "shutdown returned"
    assert_not_predicate thread, :alive?
    assert_nil thread.value
    assert_equal 1, subscribes_to("a")
  ensure
    stopping&.kill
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
    assert at_sentinel.pop(timeout: 2)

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

  # before_59043_shutdown_after_drop: fixed by #59043, not #60422.
  test "a shutdown whose UNSUBSCRIBE is lost with the connection returns" do
    build_listener
    @listener.add_subscriber("a", ->(_message) { }, nil)
    assert @pubsub.idle.pop(timeout: 2)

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
    assert @pubsub.idle.pop(timeout: 2)

    unsubscribing = Queue.new
    @pubsub.define_singleton_method(:call) do |*command|
      if command == ["unsubscribe"]
        unsubscribing << true
        raise RedisClient::ConnectionError, "connection dropped"
      end
      super(*command)
    end

    thread = listener_thread
    stopping = Thread.new do
      Thread.current.report_on_exception = false
      @listener.shutdown
    end
    assert unsubscribing.pop(timeout: 2)
    @events << :drop
    assert stopping.join(2), "shutdown returned"
    assert_not_predicate thread, :alive?
  ensure
    stopping&.kill
  end

  test "a shutdown whose UNSUBSCRIBE Redis never answers returns when next_event does" do
    build_listener
    @listener.add_subscriber("a", ->(_message) { }, nil)
    assert @pubsub.idle.pop(timeout: 2)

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

  # before_60422_shutdown_then_subscribe: a channel added once the shutdown
  # has ended the listener replaces it, and since #59043 clears @stopping
  test "a shutdown returns when a new channel replaces the listener it waits for" do
    build_listener
    @listener.add_subscriber("a", ->(_message) { }, nil)
    assert @pubsub.idle.pop(timeout: 2)
    thread = listener_thread

    # Before #60422 shutdown spins on `@thread.alive?`: hold its first look,
    # which finds the listener alive. Since #60422 it joins the thread instead
    looked, go, held, test = Queue.new, Queue.new, false, Thread.current
    thread.define_singleton_method(:alive?) do
      alive = super()
      unless held || Thread.current == test
        held = true
        looked << alive
        go.pop(timeout: 5)
      end
      alive
    end

    stopping = Thread.new { @listener.shutdown }
    wait_until("shutdown did not send UNSUBSCRIBE") { @pubsub.commands.include?(["unsubscribe"]) }
    looked.pop(timeout: 1)

    # Redis answers the UNSUBSCRIBE, the listener ends, and a task of the
    # executor that was still queued adds a channel without subscribers
    @events << ["unsubscribe", "a", 0]
    assert thread.join(2), "the listener ended"
    @listener.add_subscriber("b", ->(_message) { }, nil)
    assert_not_same thread, listener_thread
    go << true

    assert stopping.join(2), "shutdown returned"
  ensure
    stopping&.kill
  end
end
