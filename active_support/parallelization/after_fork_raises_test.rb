# frozen_string_literal: true

# Reproduces on the real executor the traces TLC finds for DrainEnds in
# after_fork_raises.cfg and after_fork_raises_stealing.cfg. Copy into
# activesupport/test/ of a rails/rails checkout and run:
#
#   cd activesupport && bin/test test/after_fork_raises_test.rb
#
# Worker#start rescues a StandardError of the parallelize_setup hooks and
# adds it to every result of that worker. A LoadError, a NotImplementedError
# or a failed assertion goes past that rescue: the worker runs its ensure,
# calls stop_worker and exits. The server then knows of no worker that died,
# so the first loop of Server#shutdown waits forever for the tests in that
# worker's queue. The assertions describe what happens on 922c7b9d65e5: they
# pass while the hazard exists.
#
# The hooks wait until Parallelization#start has returned. A worker that
# stopped before the parent registered it is registered after its stop, and
# reaped as a dead worker, which ends the loop.
require_relative "abstract_unit"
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

  test "shutdown waits forever for the tests of a worker whose setup raised a LoadError" do
    reporter = shutdown(workers: 2, raises_in: [1]) do |parallelization|
      assert_raises(Timeout::Error) do
        Timeout.timeout(3) { parallelization.shutdown }
      end
    end

    # the first worker ran its test, the test of the second has no result
    assert_equal ["test_passes"], reporter.results.map(&:name)
  end

  test "with work stealing, shutdown waits forever once the setup of every worker raised a LoadError" do
    reporter = shutdown(workers: 2, raises_in: [0, 1], work_stealing: true) do |parallelization|
      assert_raises(Timeout::Error) do
        Timeout.timeout(3) { parallelization.shutdown }
      end
    end

    assert_empty reporter.results
  end

  private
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
    end
end
