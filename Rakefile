# frozen_string_literal: true

require "bundler/gem_tasks"
require "rspec/core/rake_task"
require "rubocop/rake_task"

RSpec::Core::RakeTask.new(:spec)
RuboCop::RakeTask.new(:rubocop)

desc "Validate RBS type signatures under sig/"
task :rbs do
  sh "bundle", "exec", "rbs", "-I", "sig", "validate"
end

desc "Verify runtime conformance of public APIs against sig/hurui.rbs via rbs/test"
task "rbs:test" do
  env = {
    "RBS_TEST_RAISE" => "true",
    "RBS_TEST_LOGLEVEL" => "error",
    "RBS_TEST_OPT" => "-I sig",
    "RBS_TEST_TARGET" => "Hurui::*",
    "RBS_TEST_DOUBLE_SUITE" => "rspec"
  }
  sh env, "bundle", "exec", "rspec", "-r", "./spec/support/rbs_test_setup.rb"
end

task default: %i[spec rubocop rbs rbs:test]
