# frozen_string_literal: true

# Reproduces on the real executor the traces TLC finds for DrainEnds
# (dies_unstarted.cfg, dies_unstarted_stealing.cfg) and NoLateResult
# (starts_late.cfg). Copy into activesupport/test/ of a rails/rails checkout
# and run:
#
#   cd activesupport && bin/test test/unregistered_worker_test.rb
#
# The server knows a worker only once the worker has called start_worker, the
# first thing it does after the fork. The assertions describe what happens on
# da433622f540, with rails/rails#60320 and #60323: a worker that dies before it
# calls start_worker leaves Parallelization#shutdown waiting forever, and a
# worker that calls it after the server failed the tests in flight runs a test
# that gets no result when the worker dies in it. The run still fails then, by
# the exit status of that worker.
#
# The hook on Worker#set_process_title stands for what happens before
# start_worker: a kill or an out-of-memory kill there, or a slow start.
require_relative "abstract_unit"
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

  # Touches a file once Server#shutdown has failed the tests in flight.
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

  test "shutdown waits forever for the tests of a worker that died before start_worker" do
    OnStart.hook = ->(number) { Process.kill("KILL", Process.pid) if number == 0 }

    # round robin: the first worker gets the first test, the second the other
    shutdown(workers: 2, tests: ["test_passes", "test_passes"]) do |parallelization|
      assert_raises(Timeout::Error) do
        Timeout.timeout(3) { parallelization.shutdown }
      end
    end
  end

  test "with work stealing, shutdown waits forever once every worker died before start_worker" do
    OnStart.hook = ->(number) { Process.kill("KILL", Process.pid) }

    shutdown(workers: 2, work_stealing: true, tests: ["test_passes", "test_passes"]) do |parallelization|
      assert_raises(Timeout::Error) do
        Timeout.timeout(3) { parallelization.shutdown }
      end
    end
  end

  test "a worker that starts after the tests in flight were failed runs a test nobody fails" do
    # the second worker calls start_worker once the server has failed the
    # tests in flight, or after 3 seconds if it never does
    AfterShutdown.path = path = File.join(Dir.mktmpdir, "shutdown")
    OnStart.hook = ->(number) do
      if number == 1
        deadline = Time.now + 3
        sleep 0.05 until File.exist?(path) || Time.now > deadline
      end
    end

    reporter = shutdown(workers: 2, tests: ["test_dies", "test_dies_late"]) do |parallelization|
      Timeout.timeout(5) { parallelization.shutdown }
    end

    # with rails/rails#60323 the exit status of each worker fails the run
    teardowns, tests = reporter.results.partition { |result| result.name == "parallelize_teardown" }
    assert_equal ["test_dies"], tests.map(&:name), "test_dies_late died and has no result"
    assert_includes tests.first.failures.first.message, "result not reported"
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
