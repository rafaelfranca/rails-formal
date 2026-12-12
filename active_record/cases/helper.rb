# frozen_string_literal: true

# Stand-in for activerecord/test/cases/helper.rb of rails/rails, to run the
# tests of this repository in place against a Rails checkout, on SQLite,
# without Rails' bundle and database configuration. It does what Rails' own
# setup does that these tests rely on, and nothing else. See the README.
require "active_record"
require "active_record/fixtures"
require "active_support/testing/autorun"
require "fileutils"
require "tmpdir"

# support/global_config.rb
Thread.abort_on_exception = true

# ARTest.connect in support/connection.rb: the pools get the global async
# executor, on which the reaper's maintenance and keep_alive run
ActiveRecord.async_query_executor = :global_thread_pool
database = Dir.mktmpdir("arunit")
Minitest.after_run { FileUtils.remove_entry(database) }
ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: File.join(database, "arunit.sqlite3"))

# cases/test_case.rb, without fixtures or a schema
class ActiveRecord::TestCase < ActiveSupport::TestCase
  include ActiveRecord::TestFixtures

  self.fixture_paths = []
  self.use_transactional_tests = true
end
