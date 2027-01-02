# frozen_string_literal: true

# Replays on the real executor the traces TLC finds for DrainEnds
# (before_60331.cfg, before_60331_stealing.cfg) and NoLateResult
# (before_60331_late.cfg). Copy into activesupport/test/ of a rails/rails
# checkout and run:
#
#   cd activesupport && bin/test test/unregistered_worker_test.rb
#
# Before rails/rails#60331 the server knew a worker only once the worker had
# called start_worker, the first thing it does after the fork. A worker that
# died before that call left Parallelization#shutdown waiting forever, and a
# worker that called it after the server had failed the tests in flight ran a
# test that got no result when the worker died in it. With #60331 the parent
# registers each worker when it forks it. The assertions describe that: they
# pass on 922c7b9d65e5 and fail on 170f00632f82, its first parent.
#
# The hook on Worker#set_process_title stands for what happens before
# start_worker: a kill or an out-of-memory kill there, or a slow start.
require_relative "abstract_unit"
require "drb"
require "timeout"
require "tmpdir"
require "fileutils"

class UnregisteredWorkerTest < ActiveSupport::TestCase
  module OnStart
    singleton_class.attr_accessor :hook

    private
      def set_process_title(status)
        OnStart.hook&.call(@number) if status == "(starting)"
        super
      end
  end
  ActiveSupport::Testing::Parallelization::Worker.prepend(OnStart)

  # Touches a file once Server#shutdown has returned.
  module AfterShutdown
    singleton_class.attr_accessor :path

    def shutdown
      super
      FileUtils.touch(AfterShutdown.path) if AfterShutdown.path
    end
  end
  ActiveSupport::Testing::Parallelization::Server.prepend(AfterShutdown)

  class Victim < ActiveSupport::TestCase
    # run by the worker only
    def self.runnable_methods = []

    def test_passes
    end

    def test_dies
      Process.kill("KILL", Process.pid)
      sleep
    end

    def test_dies_late
      Process.kill("KILL", Process.pid)
      sleep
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

  teardown do
    OnStart.hook = AfterShutdown.path = nil
  end

  test "shutdown ends when a worker died before start_worker, and its exit fails the run" do
    OnStart.hook = ->(number) { Process.kill("KILL", Process.pid) if number == 0 }

    # round robin: the first worker gets the first test, the second the other
    reporter = shutdown(workers: 2, tests: ["test_passes", "test_passes"]) do |parallelization|
      Timeout.timeout(5, Minitest::Assertion, "shutdown did not end") { parallelization.shutdown }
    end

    # the test left in the queue of the dead worker has no result, as
    # rails/rails#60320 chose
    teardowns, tests = reporter.results.partition { |result| result.name == "parallelize_teardown" }
    assert_equal ["test_passes"], tests.map(&:name)
    assert_equal ["Parallelization worker 0"], teardowns.map(&:klass)
    assert_includes teardowns.first.failures.first.message, "SIGKILL"
  end

  test "with work stealing, shutdown ends once every worker died before start_worker" do
    OnStart.hook = ->(number) { Process.kill("KILL", Process.pid) }

    shutdown(workers: 2, work_stealing: true, tests: ["test_passes", "test_passes"]) do |parallelization|
      # no result was recorded, so there is no reporter: the exit statuses
      # fail the run by raising
      error = Timeout.timeout(5, Minitest::Assertion, "shutdown did not end") do
        assert_raises(RuntimeError) { parallelization.shutdown }
      end
      assert_includes error.message, "worker 0: RuntimeError: worker exited unexpectedly"
      assert_includes error.message, "worker 1: RuntimeError: worker exited unexpectedly"
    end
  end

  test "the test of a worker that starts late and dies in it is failed as not reported" do
    # the second worker calls start_worker once Server#shutdown has returned,
    # which it did before rails/rails#60331, or after 1 second
    AfterShutdown.path = path = File.join(Dir.mktmpdir, "shutdown")
    OnStart.hook = ->(number) do
      if number == 1
        deadline = Time.now + 1
        sleep 0.05 until File.exist?(path) || Time.now > deadline
      end
    end

    reporter = shutdown(workers: 2, tests: ["test_dies", "test_dies_late"]) do |parallelization|
      Timeout.timeout(5) { parallelization.shutdown }
    end

    # with rails/rails#60323 the exit status of each worker fails the run
    teardowns, tests = reporter.results.partition { |result| result.name == "parallelize_teardown" }
    assert_equal ["test_dies", "test_dies_late"], tests.map(&:name).sort
    tests.each { |test| assert_includes test.failures.first.message, "result not reported" }
    assert_equal 2, teardowns.size
  end

  private
    def shutdown(workers:, tests:, **options)
      reporter = Reporter.new
      parallelization = ActiveSupport::Testing::Parallelization.new(workers, **options)
      parallelization.start
      tests.each { |name| parallelization << [Victim, name, reporter] }

      yield parallelization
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
