# frozen_string_literal: true

# Reproduces on the real executor the traces TLC finds for DrainEnds in
# early_stop.cfg and for SetupReported in setup_unreported_stealing.cfg.
# Copy into activesupport/test/ of a rails/rails checkout and run:
#
#   cd activesupport && bin/test test/early_stop_test.rb
#
# Worker#start rescues an Interrupt around work_from_queue and nothing else.
# Any other exception that leaves it sends the worker to its ensure while
# the queues are open, as a parallelize_setup hook that raises a LoadError
# does (after_fork_raises_test.rb): an exit or a SIGTERM in a test, which
# Minitest passes through, or an error of Server#record. The worker calls
# stop_worker and exits, the server knows of no worker that died, and the
# first loop of Server#shutdown waits forever for the tests left in the
# queue of that worker.
#
# The last test is another hazard: a StandardError of a parallelize_setup
# hook is added to the results of that worker, and with work stealing the
# worker may record none. Its hook waits until the other worker has run every
# test.
#
# The assertions describe what happens on 922c7b9d65e5: they pass while the
# hazards exist.
require_relative "abstract_unit"
require "timeout"
require "tmpdir"
require "fileutils"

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

  %w[test_exits test_is_terminated test_breaks_the_reporter].each do |name|
    test "shutdown waits forever for the tests of a worker that left in #{name}" do
      reporter = shutdown([name, "test_passes", "test_passes"]) do |parallelization|
        assert_raises(Timeout::Error) do
          Timeout.timeout(3) { parallelization.shutdown }
        end
      end

      # the second worker ran its test, the second test of the first has no result
      assert_equal ["test_passes"], reporter.results.map(&:name)
    end
  end

  test "with work stealing, a run passes when the setup of a worker that ran no test raised" do
    # the hook of the first worker raises once the second has run both tests
    dir = Dir.mktmpdir
    stolen = File.join(dir, "stolen")
    hook = ->(number) do
      if number == 0
        sleep 0.05 until File.exist?(stolen)
        raise "setup broke"
      end
    end
    ActiveSupport::Testing::Parallelization.after_fork_hooks << hook

    reporter = shutdown(["test_passes", "test_passes"], work_stealing: true) do |parallelization, reporter|
      Timeout.timeout(10) { sleep 0.05 until reporter.results.size == 2 }
      FileUtils.touch(stolen)
      Timeout.timeout(10) { parallelization.shutdown }
    end

    assert_equal 2, reporter.results.size
    assert reporter.results.all?(&:passed?)
  ensure
    ActiveSupport::Testing::Parallelization.after_fork_hooks.delete(hook)
    FileUtils.rm_rf(dir)
  end

  private
    def shutdown(tests, **options)
      reporter = Reporter.new
      parallelization = ActiveSupport::Testing::Parallelization.new(2, **options)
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
