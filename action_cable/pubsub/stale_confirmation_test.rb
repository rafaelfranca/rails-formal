# frozen_string_literal: true

# Replays on the real Redis::Listener the finding of before_59023.cfg
# (Confirmed), in the window where it is likeliest: the unsubscribe runs while
# the listener waits to reconnect. Copy this file and listener_fakes.rb into
# actioncable/test/subscription_adapter/ of a rails/rails checkout and run:
#
#   cd actioncable && bin/test test/subscription_adapter/stale_confirmation_test.rb
#
# It is the second case of rails/rails#58940, with the channel removed after
# Listener#reset and before the listener connects again, which is while it
# sleeps in retry_connecting?. rails/rails#59023 drops the callbacks of
# channels without subscribers in Listener#resubscribe, once the listener is
# connected again, so after this removal too. Its first version did that in
# reset, which is before it, and left this case open.
#
# The assertions describe the fixed behaviour: they pass on 81294c50497, and
# fail on 3e89f77a1f0, the parent of #59023, where the callback of the
# subscriber that left takes the acknowledgement.
require_relative "listener_fakes"

class StaleConfirmationTest < ActionCable::TestCase
  include ListenerFakes

  teardown { listener_thread&.kill }

  test "a channel removed while the listener waits to reconnect leaves no callback to take the next acknowledgement" do
    build_listener({ reconnect_attempts: [0.5] })

    first, second = Concurrent::Event.new, Concurrent::Event.new
    removed, added = ->(_message) { }, ->(_message) { }
    @listener.add_subscriber("a", removed, -> { first.set })
    @pubsub.idle.pop

    # the connection drops before Redis acknowledges the SUBSCRIBE
    @events << :drop
    wait_until("the listener did not reset") { @listener.instance_variable_get(:@subscribed_client).nil? }

    # the subscriber leaves while the listener sleeps
    @listener.remove_subscriber("a", removed)

    # the listener connects again: resubscribe has no channel to send
    @pubsub.idle.pop
    assert_equal 1, subscribes_to("a")

    @listener.add_subscriber("a", added, -> { second.set })
    assert_equal 2, subscribes_to("a")
    @events << ["subscribe", "a", 1]
    @pubsub.idle.pop

    assert second.set?, "the subscriber that stays was not confirmed"
    assert_not first.set?, "the callback of the subscriber that left ran"
  end
end
