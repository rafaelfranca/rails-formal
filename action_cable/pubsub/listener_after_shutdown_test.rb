# frozen_string_literal: true

# An open finding of the model, listener_after_shutdown: a channel added once Listener#shutdown has returned
# starts a listener that nothing ends. Stand-ins for Redis. Copy this file
# and listener_fakes.rb into actioncable/test/subscription_adapter/ and run:
#
#   cd actioncable && bin/test test/subscription_adapter/listener_after_shutdown_test.rb
#
# Both fail on 00014aad7de.
require_relative "listener_fakes"

class ListenerAfterShutdownTest < ActionCable::TestCase
  include ListenerFakes

  teardown { listener_thread&.kill }

  # Server#restart shuts the executor down, which still runs what it has
  # queued, and then the adapter: this add_subscriber was posted before it
  test "an add_subscriber that runs once the shutdown has returned starts no listener" do
    build_listener
    @listener.add_subscriber("a", ->(_message) { }, nil)
    assert @pubsub.idle.pop(timeout: 2)
    thread = listener_thread

    stopping = Thread.new { @listener.shutdown }
    wait_until("shutdown did not send UNSUBSCRIBE") { @pubsub.commands.include?(["unsubscribe"]) }
    @events << ["unsubscribe", "a", 0]
    assert stopping.join(2), "shutdown returned"
    assert_not_predicate thread, :alive?
    sent = @pubsub.commands.size

    @listener.add_subscriber("b", ->(_message) { }, nil)
    sleep 0.2

    assert_same thread, listener_thread, "the listener's thread was replaced"
    assert_not_predicate listener_thread, :alive?
    assert_equal [], @pubsub.commands.drop(sent), "commands sent to Redis after the shutdown"
  ensure
    stopping&.kill
  end

  test "an add_subscriber that runs once a shutdown found no thread starts no listener" do
    build_listener
    @listener.shutdown

    @listener.add_subscriber("a", ->(_message) { }, nil)
    sleep 0.2

    assert_not listener_thread&.alive?, "a listener's thread runs after the shutdown"
    assert_equal [], @pubsub.commands, "commands sent to Redis after the shutdown"
  end
end
