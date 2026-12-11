# frozen_string_literal: true

# Replays on the real Redis::Listener the traces TLC finds for NoCrash in
# shutdown_during_reconnect.cfg and for ShutdownEnds in shutdown_after_drop.cfg.
# Copy this file and listener_fakes.rb into
# actioncable/test/subscription_adapter/ of a rails/rails checkout and run:
#
#   cd actioncable && bin/test test/subscription_adapter/listener_shutdown_test.rb
#
# Listener#shutdown sends UNSUBSCRIBE through when_connected, forgets the
# client and waits for the thread to end. Server#restart calls it, on every
# code reload in development.
#
# The assertions describe what happens today, on 799ca3a1988.
require_relative "listener_fakes"

class ListenerShutdownTest < ActionCable::TestCase
  include ListenerFakes

  teardown { listener_thread&.kill }

  test "a shutdown while the listener waits to reconnect ends its thread with NoMethodError" do
    # the listener sleeps for half a second before it connects again
    build_listener({ reconnect_attempts: [0.5] })
    @listener.add_subscriber("a", ->(_message) { }, nil)
    @pubsub.idle.pop

    @events << :drop
    wait_until("the listener did not reset") { @listener.instance_variable_get(:@subscribed_client).nil? }

    # shutdown finds no client and queues its block. The listener queues
    # `resubscribe` behind it, connects, runs the block of the shutdown,
    # which sets @subscribed_client to nil, and then resubscribe, which calls
    # it. The thread has abort_on_exception, so the error is raised in the
    # main thread, wherever that is: here in shutdown or just after it
    error = assert_raises(NoMethodError) do
      @listener.shutdown
      sleep 1
    end

    assert_match(/undefined method 'call' for nil/, error.message)
    assert_includes @pubsub.commands, ["unsubscribe"]
    assert_not_predicate listener_thread, :alive?
  end

  test "a shutdown whose UNSUBSCRIBE is lost with the connection never returns" do
    build_listener
    @listener.add_subscriber("a", ->(_message) { }, nil)
    @pubsub.idle.pop

    # the UNSUBSCRIBE is written to a connection that drops before Redis
    # answers it
    stopping = Thread.new { @listener.shutdown }
    wait_until("shutdown did not send UNSUBSCRIBE") { @pubsub.commands.include?(["unsubscribe"]) }
    @events << :drop

    # the listener connects again and resubscribes; nothing tells it to stop
    @pubsub.idle.pop
    assert_equal 2, subscribes_to("a")
    assert_nil stopping.join(1), "shutdown still waits for the thread"
    assert_predicate listener_thread, :alive?
  ensure
    stopping&.kill
  end
end
