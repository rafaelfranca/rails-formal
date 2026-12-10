# frozen_string_literal: true

# Replays rails/rails#60323 (before_60323.cfg). Copy into activesupport/test/
# of a rails/rails checkout and run:
#
#   cd activesupport && bin/test test/teardown_silent_test.rb
#
# A parallelize_teardown hook that raised an exception that is not a
# StandardError, or a worker process that died in it, used to leave the run
# reported as passed. These assert the fixed behaviour: the parent keeps the
# worker's non-zero exit status, and records it as a failed
# parallelize_teardown result. They fail on a086b0e5cda8, the parent of the
# fix.
require_relative "abstract_unit"
require "timeout"

class TeardownSilentTest < ActiveSupport::TestCase
  class Passing < ActiveSupport::TestCase
    # run by the worker only
    def self.runnable_methods = []

    def test_passes
    end
  end

  test "a failed assertion in parallelize_teardown fails the run" do
    assert_run_fails { raise Minitest::Assertion, "teardown assertion" }
  end

  test "a NotImplementedError in parallelize_teardown fails the run" do
    assert_run_fails { raise NotImplementedError }
  end

  test "a worker that dies in parallelize_teardown fails the run" do
    assert_run_fails { exit!(1) }
  end

  private
    def assert_run_fails(&teardown)
      ActiveSupport::Testing::Parallelization.run_cleanup_hook do |worker|
        teardown.call if worker
      end

      summary = Minitest::SummaryReporter.new(StringIO.new)
      reporter = Minitest::CompositeReporter.new(summary)

      parallelization = ActiveSupport::Testing::Parallelization.new(1)
      parallelization.start
      parallelization << [Passing, "test_passes", reporter]
      Timeout.timeout(5) { parallelization.shutdown }

      assert_not_predicate summary, :passed?
      assert_equal ["parallelize_teardown"], summary.results.map(&:name)
      assert_match "worker exited unexpectedly", summary.results.first.failures.first.message
    ensure
      ActiveSupport::Testing::Parallelization.class_variable_get(:@@run_cleanup_hooks).pop
    end
end
