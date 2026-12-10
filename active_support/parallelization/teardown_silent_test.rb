# frozen_string_literal: true

# Reproduces on the real executor the traces TLC finds for Accounted
# (teardown_other.cfg and crash_silent.cfg). Copy into activesupport/test/ of
# a rails/rails checkout and run:
#
#   cd activesupport && bin/test test/teardown_silent_test.rb
#
# The assertions describe what happens today, with rails/rails#59730 and
# without it: a parallelize_teardown hook that raises an exception that is not
# a StandardError, or a worker process that dies in it, leaves the run
# reported as passed.
require_relative "abstract_unit"
require "timeout"

class TeardownSilentTest < ActiveSupport::TestCase
  class Passing < ActiveSupport::TestCase
    # run by the worker only
    def self.runnable_methods = []

    def test_passes
    end
  end

  test "a failed assertion in parallelize_teardown does not fail the run" do
    assert_run_passes { raise Minitest::Assertion, "teardown assertion" }
  end

  test "a NotImplementedError in parallelize_teardown does not fail the run" do
    assert_run_passes { raise NotImplementedError }
  end

  test "a worker that dies in parallelize_teardown does not fail the run" do
    assert_run_passes { exit!(1) }
  end

  private
    def assert_run_passes(&teardown)
      ActiveSupport::Testing::Parallelization.run_cleanup_hook do |worker|
        teardown.call if worker
      end

      summary = Minitest::SummaryReporter.new(StringIO.new)
      reporter = Minitest::CompositeReporter.new(summary)

      parallelization = ActiveSupport::Testing::Parallelization.new(1)
      parallelization.start
      parallelization << [Passing, "test_passes", reporter]
      Timeout.timeout(5) { parallelization.shutdown }

      assert_equal 1, summary.count
      assert_predicate summary, :passed?
    ensure
      ActiveSupport::Testing::Parallelization.class_variable_get(:@@run_cleanup_hooks).pop
    end
end
