# frozen_string_literal: true

# Replays on the real Server::Socket and Connection::Subscriptions the traces
# TLC finds for NoGhost in before_59371.cfg and for NoLostChannel in
# before_59371_duplicate.cfg, and the response order behind NoServerOnly
# in before_59371_rejection.cfg. Copy this file into
# actioncable/test/server/ of a rails/rails checkout and run:
#
#   cd actioncable && bin/test test/server/command_order_test.rb
#
# A client sends subscribe, unsubscribe and subscribe for one identifier while
# the channel's `subscribed` still runs. Before rails/rails#59371 each command
# was a task of the worker pool: the unsubscribe found the subscription and ran
# `unsubscribed`, the second subscribe found the identifier and did nothing,
# the unsubscribe deleted the subscription, and the first subscribe then sent
# its confirmation, which the client takes for the
# subscription it kept. #59371 runs one connection's commands in the order
# they came. The trace TLC reports is shorter, with no first subscribe: the
# unsubscribe deletes the channel the second subscribe has just added.
#
# The second test has two subscribes for one identifier run at once, as when
# the client's guarantor sends the subscribe again after 500 ms while the first
# still runs. Both found no subscription, each made a channel and ran its
# `subscribed`, and the connection kept one: the other streams until the
# socket closes, and nothing can unsubscribe it.
#
# The assertions describe the fixed behaviour: they pass on bac9db48d2e, and
# fail on 01cd56551da, the parent of #59371. There the first leaves the
# connection without a subscription and one confirmation sent, and the second
# runs `subscribed` twice.
require "test_helper"
require "stubs/test_server"
require "active_support/core_ext/object/json"

class CommandOrderTest < ActionCable::TestCase
  class SlowChannel < ActionCable::Channel::Base
    cattr_accessor :entered, :release

    def subscribed
      entered.set
      release.wait(5)
    end

    # long enough for the subscribe that follows to run, where it can
    def unsubscribed
      sleep 0.2
    end
  end

  # Stops in `initialize`, which Subscriptions#add calls between
  # `subscriptions.key?` and `subscriptions[id_key] = subscription`
  class SlowToBuildChannel < ActionCable::Channel::Base
    cattr_accessor :building, :release, :subscribes

    def initialize(...)
      super
      building.increment
      release.wait(5)
    end

    def subscribed
      subscribes.increment
    end
  end

  class RejectOnceChannel < ActionCable::Channel::Base
    cattr_accessor :rejecting, :release, :responses

    def subscribed
      reject unless rejecting.set?
    end

    private
      def transmit_subscription_rejection
        # remove_subscription has deleted us. A retry can now get in.
        rejecting.set
        release.wait(5)
        super
        responses << :rejection
      end

      def transmit_subscription_confirmation
        super
        responses << :confirmation
      end
  end

  setup do
    @server = TestServer.new
    @server.config.allowed_request_origins = %w( http://rubyonrails.com )
    @server.config.connection_class = -> { ActionCable::Connection::Base }
    SlowChannel.entered = Concurrent::Event.new
    SlowChannel.release = Concurrent::Event.new
  end

  test "an unsubscribe and a subscribe sent while the first subscribe runs leave the subscription" do
    identifier = { channel: SlowChannel.name }.to_json
    confirmations = Concurrent::AtomicFixnum.new
    counter = ->(*) { confirmations.increment }

    ActiveSupport::Notifications.subscribed(counter, "transmit_subscription_confirmation.action_cable") do
      socket = open_socket
      socket.process
      wait_until_idle

      socket.receive({ command: "subscribe", identifier: identifier }.to_json)
      assert SlowChannel.entered.wait(5), "the first subscribe did not run"

      socket.receive({ command: "unsubscribe", identifier: identifier }.to_json)
      socket.receive({ command: "subscribe", identifier: identifier }.to_json)
      # every thread that can run does: with #59371, none but the first
      sleep 0.3

      SlowChannel.release.set
      wait_until_idle

      assert_equal [ identifier ], socket.connection.send(:subscriptions).identifiers,
        "the connection has no subscription, and #{confirmations.value} confirmation was sent"
      assert_equal 2, confirmations.value
    end
  end

  test "two subscribes for one identifier that run at once make one channel" do
    SlowToBuildChannel.building = Concurrent::AtomicFixnum.new
    SlowToBuildChannel.subscribes = Concurrent::AtomicFixnum.new
    SlowToBuildChannel.release = Concurrent::Event.new
    identifier = { channel: SlowToBuildChannel.name }.to_json

    socket = open_socket
    socket.process
    wait_until_idle

    socket.receive({ command: "subscribe", identifier: identifier }.to_json)
    socket.receive({ command: "subscribe", identifier: identifier }.to_json)
    # every thread that can run does: with #59371, one
    sleep 0.3

    SlowToBuildChannel.release.set
    wait_until_idle

    assert_equal [ identifier ], socket.connection.send(:subscriptions).identifiers
    assert_equal 1, SlowToBuildChannel.subscribes.value, "two channels ran `subscribed`, and the connection has one"
  end

  test "a rejection is sent before the confirmation of a retry" do
    RejectOnceChannel.rejecting = Concurrent::Event.new
    RejectOnceChannel.release = Concurrent::Event.new
    RejectOnceChannel.responses = Concurrent::Array.new
    identifier = { channel: RejectOnceChannel.name }.to_json
    subscribe = { command: "subscribe", identifier: identifier }.to_json
    socket = open_socket
    socket.process
    wait_until_idle

    socket.receive(subscribe)
    assert RejectOnceChannel.rejecting.wait(5), "the first subscribe did not reject"
    socket.receive(subscribe)
    sleep 0.3 # before #59371 the retry can confirm now
    RejectOnceChannel.release.set
    wait_until_idle

    assert_equal [ identifier ], socket.connection.send(:subscriptions).identifiers
    assert_equal [:rejection, :confirmation], RejectOnceChannel.responses
  end

  private
    def open_socket
      env = Rack::MockRequest.env_for "/test", "HTTP_CONNECTION" => "upgrade", "HTTP_UPGRADE" => "websocket",
        "HTTP_HOST" => "localhost", "HTTP_ORIGIN" => "http://rubyonrails.com",
        "HTTP_SEC_WEBSOCKET_VERSION" => "13", "HTTP_SEC_WEBSOCKET_KEY" => "dGhlIHNhbXBsZSBub25jZQ=="

      # Socket.new took the server itself before the WebSocket server was extracted from it
      ActionCable::Server::Socket.new(@server.respond_to?(:websocket_server) ? @server.websocket_server : @server, env)
    end

    def wait_until_idle
      executor = Concurrent.global_io_executor
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until executor.completed_task_count == executor.scheduled_task_count
        raise "the executor did not end its tasks in 5 seconds" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.01
      end
    end
end
