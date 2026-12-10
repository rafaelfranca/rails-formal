# frozen_string_literal: true

# Reproduces on the real executor the trace TLC finds for DrainEnds
# (crash_drain.cfg). Copy into activesupport/test/ of a rails/rails checkout
# and run:
#
#   cd activesupport && bin/test test/dead_worker_pending_test.rb
#
# The assertions describe what happens today: a worker process that dies while
# its queue still has a test leaves Parallelization#shutdown waiting forever,
# in the first loop of Server#shutdown.
require_relative "abstract_unit"
require "timeout"

class DeadWorkerPendingTest < ActiveSupport::TestCase
  class Victim < ActiveSupport::TestCase
    # run by the worker only
    def self.runnable_methods = []

    def test_dies
      Process.kill("KILL", Process.pid)
      sleep
    end

    def test_stranded
    end
  end

  class Reporter
    include DRb::DRbUndumped

    attr_reader :results

    def initialize
      @results = []
      @lock = Mutex.new
    end

    def synchronize(&block) = @lock.synchronize(&block)
    def prerecord(klass, name); end
    def record(result) = @results << result
  end

  test "shutdown waits forever for the tests in the queue of a worker that died" do
    assert_shutdown_hangs(workers: 1, tests: ["test_dies", "test_stranded"])
  end

  test "with work stealing, shutdown waits forever once every worker died" do
    # round robin: the second worker gets the second test, the first the others
    assert_shutdown_hangs(workers: 2, work_stealing: true, tests: ["test_dies", "test_dies", "test_stranded"])
  end

  private
    def assert_shutdown_hangs(workers:, tests:, **options)
      reporter = Reporter.new
      parallelization = ActiveSupport::Testing::Parallelization.new(workers, **options)
      parallelization.start
      tests.each { |name| parallelization << [Victim, name, reporter] }

      assert_raises(Timeout::Error) do
        Timeout.timeout(3) { parallelization.shutdown }
      end
      assert_empty reporter.results, "no test was reported"

      server = parallelization.instance_variable_get(:@queue_server)
      distributor = server.instance_variable_get(:@distributor)
      assert_predicate distributor, :pending?, "the stranded test is still in the queue"
    ensure
      parallelization.instance_variable_get(:@worker_pool).each do |pid|
        Process.kill("KILL", pid)
        Process.waitpid(pid)
      rescue Errno::ESRCH, Errno::ECHILD
        nil
      end
      DRb.stop_service
    end
end
