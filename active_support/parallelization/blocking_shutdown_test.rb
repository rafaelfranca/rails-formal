# frozen_string_literal: true

# Checks on the real executor what the blocks_*.cfg configurations say about
# rails/rails#61388, which waits for the workers in a blocking waitpid and has
# a worker that stops early report it before its teardown. Copy into
# activesupport/test/ of a rails/rails checkout and run:
#
#   cd activesupport && bin/test test/blocking_shutdown_test.rb
#
# In each test the shutdown ends, and the run fails when a test has no result.
# They were written against b06c2dc6dc94, the head of #61388, and its base
# 79aa4f68203b. What they assert holds on both, but for the tests whose name
# starts with "#61388:", which describe what only the head does.
#
# Three of these assert a hazard of the head, and fail on the base: "a run
# passes without the tests of a worker after a report that raises and a
# teardown that calls exit" (blocks_exit_in_teardown.cfg), and two the model
# leaves out, a teardown that waits for a killed worker to be reaped, and a
# test that is added while the shutdown waits.
require_relative "abstract_unit"
require "drb"
require "timeout"
require "tmpdir"
require "fileutils"

class BlockingShutdownTest < ActiveSupport::TestCase
  module OnTitle
    singleton_class.attr_accessor :hook

    private
      def set_process_title(status)
        OnTitle.hook&.call(@number, status)
        super
      end
  end
  ActiveSupport::Testing::Parallelization::Worker.prepend(OnTitle)

  class Victim < ActiveSupport::TestCase
    # run by the workers only
    def self.runnable_methods = []

    def test_passes
    end

    def test_passes_too
    end

    def test_is_slow
      sleep 0.5
    end

    def test_exits
      exit
    end

    def test_dies
      Process.kill("KILL", Process.pid)
      sleep
    end

    def test_is_terminated
      Process.kill("TERM", Process.pid)
      sleep 1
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

  # The server answers the report of an early stop as a lost connection does.
  module LosesReports
    def report_worker_error(number, error)
      raise DRb::DRbConnError, "connection closed" if error.message.include?("exit") && !error.message.include?("exited")
      super
    end
  end

  # Kills the worker at a point of the DRb call it waits for.
  module Kills
    attr_accessor :at

    def pop(number)
      return super unless at == :pop && number == 0
      super.tap { kill(@worker_pids.values.first) }
    end

    def record(reporter, result)
      kill(@worker_pids.values.first) if at == :record && result.name == "test_passes"
      super
    end

    def stop_worker(id)
      pid = @worker_pids[id]
      super
      kill(pid) if at == :stop_worker
    end

    private
      def kill(pid)
        Process.kill("KILL", pid) if pid
      rescue Errno::ESRCH
        nil
      end
  end

  teardown { OnTitle.hook = nil }

  [false, true].each do |work_stealing|
    suffix = work_stealing ? " with work stealing" : ""

    { "before it registers" => "(starting)", "before its teardown" => "(stopping)", "after a result" => "(idle)" }.each do |name, title|
      test "a worker killed #{name} fails the run#{suffix}" do
        OnTitle.hook = ->(number, status) { Process.kill("KILL", Process.pid) if number == 0 && status == title }
        run = shutdown(%w[test_passes test_passes_too test_passes], work_stealing:)
        assert_run_fails run, [9, 0] unless work_stealing && run.statuses == [0, 0]
      end
    end

    %i[pop record stop_worker].each do |at|
      test "a worker killed while the server handles its #{at} fails the run#{suffix}" do
        run = shutdown(%w[test_passes test_passes_too], work_stealing:) { |server| server.extend(Kills).at = at }
        assert run.failed?, run.inspect
      end
    end

    test "a worker killed in its teardown fails the run#{suffix}" do
      run = shutdown(%w[test_passes test_passes_too], work_stealing:, teardown: ->(number) { Process.kill("KILL", Process.pid) if number == 0 })
      assert_run_fails run, [9, 0]
    end

    test "a worker that first asks for a test after the queues were closed runs its tests#{suffix}" do
      OnTitle.hook = ->(number, status) { sleep 0.5 if status == "(starting)" }
      run = shutdown(%w[test_passes test_passes_too test_passes], work_stealing:)
      assert_equal %w[test_passes test_passes test_passes_too], run.tests.map(&:name).sort
      assert_not run.failed?, run.inspect
    end

    test "an early stop is reported once when the teardown raises too#{suffix}" do
      OnTitle.hook = ->(number, status) { sleep 0.3 if number == 1 && status == "(starting)" }
      run = shutdown(%w[test_exits test_passes], work_stealing:, teardown: ->(number) { raise "teardown broke" if number == 0 })
      assert_equal 1, run.errors.count { |message| message.include?("SystemExit: exit") }, run.inspect
      assert_equal 1, run.errors.count { |message| message.include?("teardown broke") }, run.inspect
      assert_equal 2, run.errors.size
      assert_equal [0, 0], run.statuses
    end

    test "an early stop is reported once when the teardown fails an assertion too#{suffix}" do
      OnTitle.hook = ->(number, status) { sleep 0.3 if number == 1 && status == "(starting)" }
      run = shutdown(%w[test_exits test_passes], work_stealing:, teardown: ->(number) { raise Minitest::Assertion, "no" if number == 0 })
      assert_equal 1, run.errors.count { |message| message.include?("SystemExit: exit") }, run.inspect
      assert_equal 1, run.errors.count { |message| message.include?("worker exited unexpectedly") }, run.inspect
      assert_equal 2, run.errors.size
    end

    test "an early stop whose report raises fails the run by the exit status#{suffix}" do
      OnTitle.hook = ->(number, status) { sleep 0.3 if number == 1 && status == "(starting)" }
      run = shutdown(%w[test_exits test_passes], work_stealing:, teardown: ->(number) { raise "broke" if number == 0 }) { |server| server.extend(LosesReports) }
      assert_equal 1, run.errors.count { |message| message.include?("worker exited unexpectedly") }, run.inspect
      assert_equal 1, run.errors.count { |message| message.include?("broke") }, run.inspect
    end

    test "every worker leaving early ends the shutdown#{suffix}" do
      run = shutdown(%w[test_exits test_is_terminated test_passes], work_stealing:)
      assert_equal 2, run.errors.size, run.inspect
      assert_equal [0, 0], run.statuses
    end

    test "an Interrupt of the parent while it waits ends the shutdown#{suffix}" do
      run = shutdown(%w[test_is_slow test_is_slow], work_stealing:, interrupts: [0.2])
      assert_equal %w[test_is_slow test_is_slow], run.tests.map(&:name)
      assert_equal [0, 0], run.statuses
    end

    test "a second Interrupt of the parent leaves the shutdown#{suffix}" do
      assert_raises(Interrupt) { shutdown(%w[test_is_slow test_is_slow], work_stealing:, interrupts: [0.15, 0.3]) }
    end
  end

  test "#61388: an early stop is reported also when the worker dies in its teardown" do
    run = shutdown(%w[test_exits test_passes], teardown: ->(number) { Process.kill("KILL", Process.pid) if number == 0 })
    assert_equal 1, run.errors.count { |message| message.include?("SystemExit: exit") }, run.inspect
    assert_equal 1, run.errors.count { |message| message.include?("worker exited unexpectedly") }, run.inspect
  end

  test "#61388: a run passes without the tests of a worker after a report that raises and a teardown that calls exit" do
    # the first worker exits in a parallelize_setup hook, so no test is in flight
    setup = ->(number) { exit if number == 0 }
    ActiveSupport::Testing::Parallelization.after_fork_hooks << setup
    run = shutdown(%w[test_passes test_passes_too], teardown: ->(number) { exit if number == 0 }) { |server| server.extend(LosesReports) }
    assert_equal ["test_passes_too"], run.tests.map(&:name)
    assert_equal [0, 0], run.statuses
    assert_not run.failed?, run.inspect
  ensure
    ActiveSupport::Testing::Parallelization.after_fork_hooks.delete(setup)
  end

  test "#61388: a teardown that waits for the process of a killed worker to be reaped waits in vain" do
    # the second worker is killed in its test, and the first waits in its
    # teardown until the pid is gone. The parent waits for the first worker.
    Dir.mktmpdir do |dir|
      pid_file, outcome = File.join(dir, "pid"), File.join(dir, "outcome")
      OnTitle.hook = ->(number, status) { File.write(pid_file, Process.pid) if number == 1 && status == "(starting)" }
      teardown = ->(number) do
        next unless number == 0
        deadline = Time.now + 1.5
        begin
          Process.kill(0, File.read(pid_file).to_i) while sleep(0.05) && Time.now < deadline
          File.write(outcome, "waited in vain")
        rescue Errno::ESRCH
          File.write(outcome, "reaped")
        end
      end
      run = shutdown(%w[test_passes test_dies], teardown:)
      assert run.failed?
      assert_equal "waited in vain", File.read(outcome)
    end
  end

  test "#61388: a test added while the shutdown waits is dropped without a word" do
    # the reporter adds a test as it records the first of three
    parallelization = nil
    reporter = Reporter.new
    reporter.define_singleton_method(:record) do |result|
      super(result)
      parallelization << [Victim, "test_passes_too", self] if results.size == 1
    end
    parallelization = ActiveSupport::Testing::Parallelization.new(1)
    parallelization.start
    %w[test_is_slow test_is_slow test_passes].each { |name| parallelization << [Victim, name, reporter] }
    Timeout.timeout(5) { parallelization.shutdown }
    assert_equal %w[test_is_slow test_is_slow test_passes], reporter.results.map(&:name)
  end

  test "a pid that is not a child, or was reaped by other code, does not block the shutdown" do
    run = shutdown(%w[test_passes test_passes_too]) do |server|
      server.start_worker("foreign", Process.ppid)
      reaped = fork { exit! }
      Process.waitpid(reaped)
      server.start_worker("reaped", reaped)
    end
    assert_equal 2, run.tests.size
    assert_not run.failed?
  end

  private
    Run = Struct.new(:tests, :errors, :statuses) do
      def failed? = errors.any? || tests.any? { |test| !test.passed? }
      def inspect = "#{tests.map { |test| [test.name, test.failures.map(&:message)] }} #{errors} #{statuses}"
    end

    def assert_run_fails(run, statuses)
      assert run.failed?, run.inspect
      assert_equal statuses, run.statuses
      assert_equal 1, run.errors.count { |message| message.include?("worker exited unexpectedly") }, run.inspect
    end

    def shutdown(tests, work_stealing: false, teardown: nil, interrupts: [])
      ActiveSupport::Testing::Parallelization.run_cleanup_hooks << teardown if teardown
      reporter = Reporter.new
      parallelization = ActiveSupport::Testing::Parallelization.new(2, work_stealing:)
      server = parallelization.instance_variable_get(:@queue_server)
      yield server if block_given?
      parallelization.start
      # round robin: the first worker gets the first and the third test
      tests.each { |name| parallelization << [Victim, name, reporter] }

      main = Process.pid
      interrupter = Thread.new do
        interrupts.each_with_index { |at, i| sleep at - (i.zero? ? 0 : interrupts[i - 1]); Process.kill("INT", main) }
      end
      raised = []
      begin
        Timeout.timeout(5, Minitest::Assertion, "shutdown did not end") { parallelization.shutdown }
      rescue RuntimeError => error
        # no result was recorded, so there is no reporter: the errors are raised
        raise unless error.message.start_with?("parallelize_teardown failed")
        raised = error.message.delete_prefix("parallelize_teardown failed").split("; ")
      end
      interrupter.join

      teardowns, results = reporter.results.partition { |result| result.name == "parallelize_teardown" }
      pool = parallelization.instance_variable_get(:@worker_pool)
      statuses = pool.map { |pid| status = server.worker_exit_status(pid); status && (status.exitstatus || status.termsig) }
      Run.new(results, teardowns.map { |result| result.failures.first.message } + raised, statuses)
    ensure
      interrupter&.kill
      ActiveSupport::Testing::Parallelization.run_cleanup_hooks.delete(teardown) if teardown
      parallelization.instance_variable_get(:@worker_pool).each do |pid|
        Process.kill("KILL", pid)
        Process.waitpid(pid)
      rescue Errno::ESRCH, Errno::ECHILD
        nil
      end
      DRb.stop_service
    end
end
