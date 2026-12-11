# frozen_string_literal: true

# Replays on the real Channel::Base the trace TLC finds for ConfirmedOnce in
# before_59751.cfg. Copy this file into actioncable/test/channel/ of a
# rails/rails checkout and run:
#
#   cd actioncable && bin/test test/channel/double_confirmation_test.rb
#
# A channel that streams has two callers of ensure_confirmation_sent: the
# end of subscribe_to_channel, on the worker, and the success callback of
# stream_from, which the subscription adapter runs on another thread. Both
# decrement the counter, both read it at zero, and both test
# subscription_confirmation_sent? before either has set it. rails/rails#59751
# claims the confirmation with an AtomicBoolean before it is sent.
#
# The assertions describe the fixed behaviour: they pass on 5a046ace6cf and
# 81294c50497, and fail on 2f95bdff2db1, the parent of #59751, with two
# confirmations.
require "test_helper"
require "stubs/test_socket"

class DoubleConfirmationTest < ActionCable::TestCase
  # Keeps the success callback of stream_from for the test to run, as the
  # Redis listener or the async adapter runs it in a thread of its own.
  class HeldAdapter < SuccessAdapter
    attr_reader :success_callback

    def subscribe(channel, callback, success_callback = nil)
      subscriber_map[channel] << callback
      @success_callback = success_callback
    end
  end

  class RoomChannel < ActionCable::Channel::Base
    def subscribed
      stream_from "room"
    end
  end

  test "the worker and the callback of stream_from send the confirmation once between them" do
    connection = TestSocket.new(subscription_adapter: HeldAdapter)
    channel = RoomChannel.new(connection, "{id: 1}")

    decremented, go_on = Concurrent::CountDownLatch.new, Concurrent::CountDownLatch.new
    sending, finish_sending = Concurrent::CountDownLatch.new, Concurrent::CountDownLatch.new
    confirmations = Concurrent::AtomicFixnum.new

    # the worker stops between its decrement and its read of the counter
    counter = channel.instance_variable_get(:@defer_subscription_confirmation_counter)
    counter.define_singleton_method(:decrement) do |*args|
      value = super(*args)
      if value == 1
        decremented.count_down
        go_on.wait(5)
      end
      value
    end

    # the first confirmation stops before it is written and the flag set
    connection.define_singleton_method(:transmit) do |message|
      if message[:type] == "confirm_subscription" && confirmations.increment == 1
        sending.count_down
        finish_sending.wait(5)
      end
      super(message)
    end

    worker = Thread.new { channel.subscribe_to_channel }
    assert decremented.wait(5), "the worker did not decrement the counter"

    # the success callback of stream_from: the counter is at zero, so it sends
    callback = Thread.new { connection.pubsub.success_callback.call }
    assert sending.wait(5), "the callback did not send the confirmation"

    # the worker reads the counter at zero too, and tests the flag
    go_on.count_down
    worker.join(5)
    assert_equal 1, confirmations.value, "the worker sent the confirmation while the callback was sending it"

    finish_sending.count_down
    callback.join(5)
    assert_equal 1, confirmations.value
    assert_equal 1, connection.transmissions.count { |t| connection.decode(t)["type"] == "confirm_subscription" }
    assert_predicate channel, :subscription_confirmation_sent?
  ensure
    go_on&.count_down
    finish_sending&.count_down
    worker&.join(5)
    callback&.join(5)
  end
end
