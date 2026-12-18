# frozen_string_literal: true

require "rake"
require "rake/tasklib"
require_relative "../hurui"

module Hurui
  # Rake task integration for running Hurui from a project's `Rakefile`.
  #
  # @example
  #   require "hurui/rake_task"
  #   Hurui::RakeTask.new(:hurui) do |t|
  #     t.options = ["--since", "origin/main", "--min-score", "0.85"]
  #   end
  #
  # @api public
  class RakeTask < ::Rake::TaskLib
    attr_accessor :name, :options, :fail_on_error

    def initialize(name = :hurui)
      super()
      @name = name
      @options = []
      @fail_on_error = true
      yield self if block_given?
      define_task
    end

    private

    def define_task
      desc "Run Hurui mutation testing" unless ::Rake.application.last_description
      task(name) do |_, task_args|
        argv = Array(options).map(&:to_s) + Array(task_args.extras)
        status = Hurui::CLI.new(argv).run
        abort("Hurui failed with exit status #{status}") if fail_on_error && status != 0
      end
    end
  end
end
