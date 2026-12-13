# frozen_string_literal: true

# Replays rails/rails#60472 (before_60472*) against a PostgreSQL server:
# before it the Listener had no stopped state, so a subscribe that reached
# the adapter once it was shut down was confirmed when its channel still had
# a subscriber (before_60472_confirmation), started a listener that nothing
# ended when the shutdown found none (before_60472, before_60472_subscribe),
# and that listener posted to the executor Server#restart shut down
# (before_60472_restart). Copy into actioncable/test/subscription_adapter/
# and run, with libpq's environment naming a database nothing else uses:
#
#   cd actioncable && PGDATABASE=activerecord_unittest bin/test test/subscription_adapter/postgresql_shutdown_test.rb
#
# All three pass on c7c03a3c608, the merge of #60472, and fail on
# 86f940161bd, its first parent.
require "test_helper"
require "active_record"
require "action_cable/subscription_adapter/postgresql"
require "active_support/core_ext/hash/indifferent_access"

class PostgresqlShutdownTest < ActionCable::TestCase
  setup do
    ActiveRecord::Base.establish_connection(adapter: "postgresql", database: ENV.fetch("PGDATABASE"))
    @server = ActionCable::Server::Base.new(config: ActionCable::Server::Configuration.new)
    @server.config.cable = { adapter: "postgresql", id: "rails-formal-#{SecureRandom.hex(4)}" }.with_indifferent_access
    @server.config.logger = Logger.new(nil)
    @adapters = []
  end

  teardown do
    @adapters.each { |adapter| listener_thread(adapter)&.kill&.join(2) }
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  # The channel has a subscriber from before the shutdown, which ended the
  # listener: SubscriberMap#add_subscriber skips add_channel and calls
  # on_success itself
  test "a subscriber added to a channel that had one when the adapter was shut down is not confirmed" do
    adapter = pubsub
    confirmed = Concurrent::Event.new
    adapter.subscribe("a", ->(_message) { }, -> { confirmed.set })
    assert confirmed.wait(3)

    Timeout.timeout(5) { adapter.shutdown }
    assert_not_predicate listener_thread(adapter), :alive?

    late = Concurrent::Event.new
    adapter.subscribe("a", ->(_message) { }, -> { late.set })
    # add_subscriber is a task of the executor, and calls the callback
    # under @sync: it has run once the channel has both and @sync is free
    wait_for_subscribers(adapter, "a", 2)

    assert_not_predicate late, :set?, "a subscriber was confirmed after the shutdown"
  end

  test "a subscribe once a shutdown found no listener starts none" do
    adapter = pubsub
    adapter.shutdown

    adapter.subscribe("a", ->(_message) { }, nil)
    # Listener.new starts the thread in subscribe. A listener that starts
    # it in add_channel has done so once its add_subscriber has run, and an
    # adapter without a listener starts nothing
    wait_for_subscribers(adapter, "a", 1) if adapter.instance_variable_get(:@listener)

    assert_not listener_thread(adapter)&.alive?, "a listener of the adapter that was shut down runs"
    assert_equal 0, backends, "PostgreSQL has a connection of that adapter"
  end

  # A channel that streams in the worker pool while the server restarts has
  # the old adapter, whose executor rejects the post: SerializedExecution
  # then runs add_subscriber in the caller. The listener it starts posts the
  # confirmation to that executor, and its thread has abort_on_exception
  test "a subscribe to the adapter of a server that restarted raises nothing in the main thread" do
    adapter = pubsub
    Timeout.timeout(5) { @server.restart }

    # The executor rejects the post, so add_subscriber, and with it the
    # start of any thread, has run when subscribe returns. The thread may
    # be in wait_for_notify(1) by the time its LISTEN is queued, so it
    # posts within a second or so; abort_on_exception raises here while
    # this thread waits for it to end
    raised = thread = ended = nil
    begin
      adapter.subscribe("late", ->(_message) { }, -> { })
      if (thread = listener_thread(adapter))
        ended = wait_until(5) { !thread.alive? }
        # a thread that is still there posts nothing after this
        thread.kill.join
        sleep 0.05
      end
    rescue Concurrent::RejectedExecutionError => error
      raised = error
    end
    assert ended, "the listener that was started did not end" if thread

    assert_nil raised
    assert_not listener_thread(adapter)&.alive?, "a listener of the adapter that was shut down runs"
  end

  private
    def pubsub
      @server.pubsub.tap { |adapter| @adapters << adapter }
    end

    def listener_thread(adapter)
      adapter.instance_variable_get(:@listener)&.instance_variable_get(:@thread)
    end

    # the connections with_subscriptions_connection names after the adapter
    def backends
      ActiveRecord::Base.lease_connection.select_value(
        "SELECT count(*) FROM pg_stat_activity WHERE application_name = '#{@server.config.cable[:id]}'"
      )
    end

    def wait_for_subscribers(adapter, channel, count)
      listener = adapter.instance_variable_get(:@listener)
      subscribers = listener.instance_variable_get(:@subscribers)
      assert wait_until(3) { subscribers.key?(channel) && subscribers[channel].size == count }, "add_subscriber did not run"
      listener.instance_variable_get(:@sync).synchronize { }
    end

    def wait_until(timeout)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      until (result = yield)
        return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.005
      end
      result
    end
end
