# frozen_string_literal: true

# Replays on the real executor the traces TLC finds for DrainEnds in
# before_60363.cfg and before_60363_stealing.cfg. Copy into
# activesupport/test/ of a rails/rails checkout and run:
#
#   cd activesupport && bin/test test/after_fork_raises_test.rb
#
# Worker#start rescues a StandardError of the parallelize_setup hooks and
# adds it to every result of that worker. A LoadError, a NotImplementedError
# or a failed assertion goes past that rescue. Before rails/rails#60363 the
# worker ran its ensure, called stop_worker and exited: the server knew of no
# worker that died, and the first loop of Server#shutdown waited forever for
# the tests in that worker's queue. With #60363 the worker rescues the
# exception, reports it and does not call stop_worker, so the server reaps it
# as a worker that died, and the process ends with a status of zero. The
# assertions describe that: they pass on e98e4d81f5f6 and fail on
# a157e4977455, its first parent.
#
# The hooks wait until Parallelization#start has returned. A worker that
# stopped before the parent registered it was registered after its stop, and
# reaped as a dead worker, which ended the loop before #60363 too.
require_relative "abstract_unit"
require "drb"
require "timeout"
require "tmpdir"
require "fileutils"

class AfterForkRaisesTest < ActiveSupport::TestCase
  class Victim < ActiveSupport::TestCase
    # run by the worker only
    def self.runnable_methods = []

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
    def record(result) = @results << result
  end

  test "shutdown ends when the setup of a worker raised a LoadError, and its report fails the run once" do
    statuses = nil
    reporter = shutdown(workers: 2, raises_in: [1]) do |parallelization|
      Timeout.timeout(5, Minitest::Assertion, "shutdown did not end") { parallelization.shutdown }
      statuses = exit_statuses(parallelization)
    end

    # the first worker ran its test, and the test of the second has no result,
    # as rails/rails#60320 chose
    teardowns, tests = reporter.results.partition { |result| result.name == "parallelize_teardown" }
    assert_equal ["test_passes"], tests.map(&:name)
    # the report is the only failure: the worker exited with a status of zero
    assert_equal ["Parallelization worker 1"], teardowns.map(&:klass)
    assert_includes teardowns.first.failures.first.message, "LoadError: cannot load such file"
    assert_equal [0, 0], statuses
  end

  test "with work stealing, shutdown ends once the setup of every worker raised a LoadError" do
    reporter = shutdown(workers: 2, raises_in: [0, 1], work_stealing: true) do |parallelization|
      # no result was recorded, so there is no reporter: the reports fail the
      # run by raising
      error = Timeout.timeout(5, Minitest::Assertion, "shutdown did not end") do
        assert_raises(RuntimeError) { parallelization.shutdown }
      end
      assert_includes error.message, "worker 0: LoadError: cannot load such file"
      assert_includes error.message, "worker 1: LoadError: cannot load such file"
      assert_equal [0, 0], exit_statuses(parallelization)
    end

    assert_empty reporter.results
  end

  private
    def exit_statuses(parallelization)
      server = parallelization.instance_variable_get(:@queue_server)
      parallelization.instance_variable_get(:@worker_pool).map { |pid| server.worker_exit_status(pid)&.exitstatus }
    end

    def shutdown(workers:, raises_in:, **options)
      started = File.join(Dir.mktmpdir, "started")
      hook = ->(number) do
        if raises_in.include?(number)
          sleep 0.05 until File.exist?(started)
          raise LoadError, "cannot load such file -- missing"
        end
      end
      ActiveSupport::Testing::Parallelization.after_fork_hooks << hook

      reporter = Reporter.new
      parallelization = ActiveSupport::Testing::Parallelization.new(workers, **options)
      parallelization.start
      # round robin: each worker gets one test
      workers.times { parallelization << [Victim, "test_passes", reporter] }
      FileUtils.touch(started)

      yield parallelization
      reporter
    ensure
      ActiveSupport::Testing::Parallelization.after_fork_hooks.delete(hook)
      parallelization.instance_variable_get(:@worker_pool).each do |pid|
        Process.kill("KILL", pid)
        Process.waitpid(pid)
      rescue Errno::ESRCH, Errno::ECHILD
        nil
      end
      DRb.stop_service
      FileUtils.rm_rf(File.dirname(started))
    end
end
