# frozen_string_literal: true

# Replays on the real executor what before_60363.cfg shows for a hook, for the
# exceptions that leave a test, and shows what early_stop_report_fails.cfg
# checks. Copy into activesupport/test/ of a rails/rails checkout and run:
#
#   cd activesupport && bin/test test/early_stop_test.rb
#
# Worker#start rescued an Interrupt around work_from_queue and nothing else.
# Any other exception that left it sent the worker to its ensure while the
# queues were open, as a parallelize_setup hook that raises a LoadError did
# (after_fork_raises_test.rb): an exit or a SIGTERM in a test, which Minitest
# passes through, or an error of Server#record. The worker called stop_worker
# and exited, the server knew of no worker that died, and the first loop of
# Server#shutdown waited forever for the tests left in the queue of that
# worker.
#
# With rails/rails#60363 the worker rescues the exception and reports it.
# The process ends with a status of zero, so the report is the only thing
# that fails the run. When the report raises in the worker, the process ends
# with a non-zero status, and that fails the run (rails/rails#60323).
#
# The assertions describe that: they pass on e98e4d81f5f6, its merge, and on
# 18d78f77bdf5, the merge of rails/rails#61388, and fail on a157e4977455, the
# first parent of #60363.
require_relative "abstract_unit"
require "drb"
require "timeout"

class EarlyStopTest < ActiveSupport::TestCase
  class Victim < ActiveSupport::TestCase
    # run by the workers only
    def self.runnable_methods = []

    def test_exits
      exit
    end

    def test_is_terminated
      Process.kill("TERM", Process.pid)
      sleep 1
    end

    def test_breaks_the_reporter
    end

    def test_passes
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

    def record(result)
      raise "reporter broke" if result.name == "test_breaks_the_reporter"
      @results << result
    end
  end

  # The server answers the report of an early stop as a lost connection does.
  module LosesReports
    def report_worker_error(number, error)
      raise DRb::DRbConnError, "connection closed" unless error.message.include?("worker exited unexpectedly")
      super
    end
  end

  {
    "test_exits" => "SystemExit: exit",
    "test_is_terminated" => "SignalException: SIGTERM",
    "test_breaks_the_reporter" => "reporter broke"
  }.each do |name, message|
    test "shutdown ends when a worker left in #{name}, and its report fails the run once" do
      statuses = nil
      reporter = shutdown([name, "test_passes", "test_passes"]) do |parallelization|
        Timeout.timeout(5, Minitest::Assertion, "shutdown did not end") { parallelization.shutdown }
        statuses = exit_statuses(parallelization)
      end

      # the second worker ran its test, and the second test of the first has
      # no result, as rails/rails#60320 chose
      teardowns, tests = reporter.results.partition { |result| result.name == "parallelize_teardown" }
      assert_equal 1, tests.count { |test| test.name == "test_passes" }
      # the report is the only worker failure: both exited with a status of zero
      assert_equal ["Parallelization worker 0"], teardowns.map(&:klass)
      assert_includes teardowns.first.failures.first.message, message
      assert_equal [0, 0], statuses
    end
  end

  test "with work stealing, shutdown ends once every worker left in test_exits" do
    statuses = nil
    # whichever worker takes a test, stolen or its own, leaves in it
    reporter = shutdown(["test_exits", "test_exits"], work_stealing: true) do |parallelization|
      Timeout.timeout(5, Minitest::Assertion, "shutdown did not end") { parallelization.shutdown }
      statuses = exit_statuses(parallelization)
    end

    teardowns, tests = reporter.results.partition { |result| result.name == "parallelize_teardown" }
    # @in_flight has one entry for the two, which have the same name
    assert_equal ["test_exits"], tests.map(&:name)
    tests.each { |test| assert_includes test.failures.first.message, "result not reported" }
    assert_equal ["Parallelization worker 0", "Parallelization worker 1"], teardowns.map(&:klass).sort
    assert_equal [0, 0], statuses
  end

  test "a worker whose report of an early stop raises exits with a non-zero status, which fails the run" do
    statuses = nil
    reporter = shutdown(["test_exits", "test_passes", "test_passes"], loses_reports: true) do |parallelization|
      Timeout.timeout(5, Minitest::Assertion, "shutdown did not end") { parallelization.shutdown }
      statuses = exit_statuses(parallelization)
    end

    teardowns = reporter.results.select { |result| result.name == "parallelize_teardown" }
    assert_equal ["Parallelization worker 0"], teardowns.map(&:klass)
    assert_includes teardowns.first.failures.first.message, "worker exited unexpectedly"
    assert_equal [1, 0], statuses
  end

  private
    def exit_statuses(parallelization)
      server = parallelization.instance_variable_get(:@queue_server)
      parallelization.instance_variable_get(:@worker_pool).map { |pid| server.worker_exit_status(pid)&.exitstatus }
    end

    def shutdown(tests, loses_reports: false, **options)
      reporter = Reporter.new
      parallelization = ActiveSupport::Testing::Parallelization.new(2, **options)
      parallelization.instance_variable_get(:@queue_server).extend(LosesReports) if loses_reports
      parallelization.start
      # round robin: the first worker gets the first and the third test
      tests.each { |name| parallelization << [Victim, name, reporter] }

      yield parallelization, reporter
      reporter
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
