# frozen_string_literal: true

# Reproduces on the real executor the trace TLC finds for SetupReported in
# setup_unreported_stealing.cfg. Copy into activesupport/test/ of a
# rails/rails checkout and run:
#
#   cd activesupport && bin/test test/setup_unreported_test.rb
#
# A StandardError of a parallelize_setup hook is added to the results of that
# worker, and with work stealing the worker may record none. The hook waits
# until the other worker has run every test. The assertions describe what
# happens on e98e4d81f5f6: they pass while the hazard exists.
require_relative "abstract_unit"
require "drb"
require "timeout"
require "tmpdir"
require "fileutils"

class SetupUnreportedTest < ActiveSupport::TestCase
  class Victim < ActiveSupport::TestCase
    # run by the workers only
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

    reporter = Reporter.new
    parallelization = ActiveSupport::Testing::Parallelization.new(2, work_stealing: true)
    parallelization.start
    2.times { parallelization << [Victim, "test_passes", reporter] }
    Timeout.timeout(10) { sleep 0.05 until reporter.results.size == 2 }
    FileUtils.touch(stolen)
    Timeout.timeout(10) { parallelization.shutdown }

    assert_equal 2, reporter.results.size
    assert reporter.results.all?(&:passed?)
  ensure
    ActiveSupport::Testing::Parallelization.after_fork_hooks.delete(hook)
    parallelization.instance_variable_get(:@worker_pool).each do |pid|
      Process.kill("KILL", pid)
      Process.waitpid(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
    DRb.stop_service
    FileUtils.rm_rf(dir)
  end
end
