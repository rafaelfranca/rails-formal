# frozen_string_literal: true

# Replays on the real Server::Socket and its MessageBuffer the traces TLC
# finds for NoGhost in open_buffer.cfg and for NoStuckCommand in
# open_buffer_stuck.cfg. Copy this file into actioncable/test/server/ of a
# rails/rails checkout and run:
#
#   cd actioncable && bin/test test/server/open_buffer_test.rb
#
# The event loop thread gives each command to MessageBuffer#append, which
# buffers it until Socket#handle_open, on a thread of the worker pool, calls
# process!. Neither takes a lock. process! sets @processing and then posts
# the buffered commands one by one; append reads @processing and then posts
# or buffers.
#
# - A command that arrives while process! posts the buffered ones is posted
#   before those that are left, so it runs before commands the client sent
#   earlier. An unsubscribe and then a subscribe for one identifier run as
#   subscribe, unsubscribe: the client is confirmed, and the server has no
#   subscription.
# - A command whose append read @processing before process! set it is
#   buffered after process! has emptied the buffer, and nothing reads it.
#
# Each test puts the event loop's call at that point of the worker's, from
# another thread, as the event loop is.
#
# The assertions describe what should hold: both tests fail on bf8b363f87f.
require "test_helper"
require "stubs/test_server"
require "active_support/core_ext/object/json"

class OpenBufferTest < ActionCable::TestCase
  class Connection < ActionCable::Connection::Base
    cattr_accessor :log

    def handle_incoming(payload)
      log << payload["command"]
    end
  end

  setup do
    @server = TestServer.new
    @server.config.allowed_request_origins = %w( http://rubyonrails.com )
    @server.config.connection_class = -> { Connection }
    Connection.log = Concurrent::Array.new
  end

  test "a command that arrives while the buffered ones are posted runs after them" do
    socket = open_socket
    buffer = socket.send(:message_buffer)

    # before handle_open: buffered
    buffer.append({ command: "unsubscribe" }.to_json)

    # the event loop's next command, between `@processing = true` and the
    # first `buffered_messages.shift`. With a lock around process! it waits
    # for the lock instead, and the worker goes on.
    event_loop = nil
    buffer.send(:buffered_messages).define_singleton_method(:shift) do
      event_loop ||= Thread.new { socket.on_message({ command: "subscribe" }.to_json) }.tap { |thread| thread.join(0.3) }
      super()
    end

    socket.process
    wait_until_idle
    event_loop.join
    wait_until_idle

    assert_equal %w[ unsubscribe subscribe ], Connection.log.to_a
  end

  test "a command that arrives as handle_open ends is not left in the buffer" do
    socket = open_socket
    buffer = socket.send(:message_buffer)
    read, opened = Concurrent::Event.new, Concurrent::Event.new

    # the event loop's command: it reads @processing, and handle_open runs
    # to its end before it goes on. With a lock around append, handle_open
    # waits for it instead.
    buffer.define_singleton_method(:processing?) do
      super().tap do
        read.set
        opened.wait(0.5)
      end
    end
    event_loop = Thread.new { socket.on_message({ command: "subscribe" }.to_json) }
    assert read.wait(5)

    socket.process
    sleep 0.3
    opened.set
    event_loop.join
    wait_until_idle

    assert_equal %w[ subscribe ], Connection.log.to_a, "the command is in the buffer, which nothing reads"
  end

  private
    def open_socket
      env = Rack::MockRequest.env_for "/test", "HTTP_CONNECTION" => "upgrade", "HTTP_UPGRADE" => "websocket",
        "HTTP_HOST" => "localhost", "HTTP_ORIGIN" => "http://rubyonrails.com",
        "HTTP_SEC_WEBSOCKET_VERSION" => "13", "HTTP_SEC_WEBSOCKET_KEY" => "dGhlIHNhbXBsZSBub25jZQ=="

      ActionCable::Server::Socket.new(@server.websocket_server, env)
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
