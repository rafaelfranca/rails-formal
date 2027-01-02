# frozen_string_literal: true

# Replays rails/rails#60320 (before_60320.cfg and before_60320_stealing.cfg).
# Copy into activesupport/test/ of a rails/rails checkout and run:
#
#   cd activesupport && bin/test test/dead_worker_pending_test.rb
#
# A worker process that dies while its queue still has a test used to leave
# Parallelization#shutdown waiting forever, in the first loop of
# Server#shutdown. These assert the fixed behaviour: the shutdown returns, and
# the test the worker died in is failed as not reported, and since
# rails/rails#60323 so is the worker, by its exit status. The tests left in its
# queue get no result. They pass on da433622f540 and fail on 2a50fce994f9, the
# parent of the fix.
require_relative "abstract_unit"
require "drb"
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

  test "shutdown returns when a worker dies with tests left in its queue" do
    assert_shutdown_fails_dead_test(workers: 1, tests: ["test_dies", "test_stranded"])
  end

  test "with work stealing, shutdown returns when every worker dies" do
    # round robin: the second worker gets the second test, the first the others
    assert_shutdown_fails_dead_test(workers: 2, work_stealing: true, tests: ["test_dies", "test_dies", "test_stranded"])
  end

  private
    def assert_shutdown_fails_dead_test(workers:, tests:, **options)
      reporter = Reporter.new
      parallelization = ActiveSupport::Testing::Parallelization.new(workers, **options)
      parallelization.start
      tests.each { |name| parallelization << [Victim, name, reporter] }

      begin
        Timeout.timeout(5) { parallelization.shutdown }
      rescue Timeout::Error
        flunk "shutdown waited forever for the tests of a dead worker"
      end

      teardowns, dead = reporter.results.partition { |result| result.name == "parallelize_teardown" }
      assert_equal ["test_dies"], dead.map(&:name).uniq, "only the tests the workers died in are reported"
      dead.each { |result| assert_includes result.failures.first.message, "result not reported" }
      # with rails/rails#60323, the exit status of each worker fails the run too
      assert_equal workers, teardowns.size
      teardowns.each { |result| assert_includes result.failures.first.message, "worker exited unexpectedly" }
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
