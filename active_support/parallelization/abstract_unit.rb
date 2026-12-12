# frozen_string_literal: true

# Stand-in for activesupport/test/abstract_unit.rb of rails/rails, which the
# tests of this directory require_relative, to run them in place against a
# Rails checkout without Rails' bundle. Copied into activesupport/test/ of
# rails/rails, a test gets the real one instead. See the README.
require "active_support"
require "active_support/test_case"
require "active_support/testing/autorun"

Thread.abort_on_exception = true
