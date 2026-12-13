# frozen_string_literal: true

# Replays rails/rails#60450 (before_60450): a subscriber added once
# Listener#shutdown had returned was confirmed when its channel was still in
# @subscribers, although nothing listened. Stand-ins for Redis. Copy this file
# and listener_fakes.rb into actioncable/test/subscription_adapter/ and run:
#
#   cd actioncable && bin/test test/subscription_adapter/confirmation_after_shutdown_test.rb
#
# Both pass on 68048325dc1, the merge of #60450, and fail on 1bb275c5ef0,
# its first parent.
require_relative "listener_fakes"

class ConfirmationAfterShutdownTest < ActionCable::TestCase
  include ListenerFakes

  teardown { listener_thread&.kill }

  # The channel has a subscriber from before the shutdown, which ended the
  # listener: SubscriberMap#add_subscriber skips add_channel and calls
  # on_success itself
  test "a subscriber added to a channel that had one when the listener was shut down is not confirmed" do
    build_listener
    first = ->(_message) { }
    @listener.add_subscriber("a", first, nil)
    assert @pubsub.idle.pop(timeout: 2)

    stopping = Thread.new { @listener.shutdown }
    wait_until("shutdown did not send UNSUBSCRIBE") { @pubsub.commands.include?(["unsubscribe"]) }
    @events << ["unsubscribe", "a", 0]
    assert stopping.join(2), "shutdown returned"

    confirmed = false
    @listener.add_subscriber("a", ->(_message) { }, -> { confirmed = true })

    assert_not confirmed, "a subscriber was confirmed after the shutdown"

    # the unsubscribe of the first one, as when its connection closes
    @listener.remove_subscriber("a", first)
    assert_not_predicate listener_thread, :alive?
  ensure
    stopping&.kill
  end

  # The channel has a subscriber that add_channel ignored, after a shutdown
  # that found no thread
  test "a second subscriber added to a channel once a shutdown found no thread is not confirmed" do
    build_listener
    @listener.shutdown

    @listener.add_subscriber("a", ->(_message) { }, nil)
    confirmed = false
    @listener.add_subscriber("a", ->(_message) { }, -> { confirmed = true })

    assert_not confirmed, "a subscriber was confirmed after the shutdown"
    assert_nil listener_thread
  end
end
