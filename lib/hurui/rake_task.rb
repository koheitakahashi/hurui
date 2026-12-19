# frozen_string_literal: true

require "English"
require "rbconfig"
require "rake"
require "rake/tasklib"
require_relative "../hurui"

module Hurui
  # Rake task integration for running Hurui from a project's `Rakefile`.
  # Spawns a clean Ruby subprocess by default so RSpec, Rails, Coverage, and Mutant Schemata
  # never pollute the host Rake process.
  #
  # @example
  #   require "hurui/rake_task"
  #   Hurui::RakeTask.new(:hurui) do |task|
  #     task.options = ["--since", "origin/main", "--min-score", "0.85"]
  #   end
  #
  # @api public
  class RakeTask < ::Rake::TaskLib
    attr_accessor :name, :options, :fail_on_error, :ruby_opts, :verbose, :in_process

    def initialize(name = :hurui)
      super()
      @name = name
      @options = []
      @fail_on_error = true
      @ruby_opts = []
      @verbose = false
      @in_process = false
      yield self if block_given?
      define_task
    end

    private

    def define_task
      desc "Run Hurui mutation testing" unless ::Rake.application.last_description
      task(name) do |_, task_args|
        argv = Array(options).map(&:to_s) + Array(task_args.extras)
        status = run_cli(argv)
        abort("Hurui failed with exit status #{status}") if fail_on_error && status != 0
      end
    end

    def run_cli(argv)
      return Hurui::CLI.new(argv).run if in_process

      exe_path = File.expand_path("../../exe/hurui", __dir__)
      cmd = [RbConfig.ruby, *Array(ruby_opts).map(&:to_s), exe_path, *argv]
      warn(cmd.join(" ")) if verbose
      system(*cmd)
      return $CHILD_STATUS.exitstatus if $CHILD_STATUS&.exitstatus
      return 128 + $CHILD_STATUS.termsig if $CHILD_STATUS&.termsig

      1
    end
  end
end
