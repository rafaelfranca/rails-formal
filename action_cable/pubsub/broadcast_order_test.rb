# frozen_string_literal: true

# Replays on the real SubscriberMap::Async the trace TLC finds for InOrder in
# async_broadcast_order.cfg and broadcast_order.cfg. Copy into
# actioncable/test/subscription_adapter/ of a rails/rails checkout and run:
#
#   cd actioncable && bin/test test/subscription_adapter/broadcast_order_test.rb
#
# SubscriberMap::Async#invoke_callback posts one task for each subscriber and
# message to the server's executor, a pool of up to ten threads that keeps no
# order between its tasks. The Redis adapter's listener is such a map too.
#
# The assertions describe what happens today, on 5a046ace6cf. The second test
# depends on how the threads are scheduled: it reports what it saw.
require "test_helper"

class BroadcastOrderTest < ActionCable::TestCase
  # runs the tasks it was given, the newest first
  class NewestFirstExecutor
    def initialize
      @tasks = []
    end

    def post(task = nil, &block)
      @tasks << (task || block)
    end

    def run
      @tasks.pop.call until @tasks.empty?
    end
  end

  test "nothing but the executor orders two broadcasts to one subscriber" do
    executor = NewestFirstExecutor.new
    map = ActionCable::SubscriptionAdapter::SubscriberMap::Async.new(executor)
    received = []
    map.add_subscriber("a", ->(message) { received << message }, nil)
    executor.run

    map.broadcast("a", 1)
    map.broadcast("a", 2)
    executor.run

    assert_equal [2, 1], received
  end

  test "the server's executor delivers some broadcasts out of order" do
    executor = ActionCable::Server::ThreadedExecutor.new(name: "streamer")
    map = ActionCable::SubscriptionAdapter::SubscriberMap::Async.new(executor)
    received = Queue.new
    map.add_subscriber("a", ->(message) { received << message }, nil)
    sleep 0.2

    count = 20_000
    count.times { |i| map.broadcast("a", i) }
    messages = Array.new(count) { received.pop(timeout: 5) }

    assert_equal count.times.to_a, messages.sort, "every broadcast is delivered once"
    swapped = messages.each_cons(2).count { |a, b| b < a }
    puts "#{RUBY_DESCRIPTION}: #{swapped} of #{count} broadcasts arrived before an earlier one"
  ensure
    executor&.shutdown
  end
end
