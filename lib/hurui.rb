# frozen_string_literal: true

require_relative "hurui/version"

# Hurui (ふるい = sieve) — Fast, Pure-Ruby mutation testing for Ruby & Rails (RSpec).
#
# @api public
module Hurui
  # Base error class for all Hurui errors.
  # @api public
  class Error < StandardError; end

  # Raised when configuration values or `.hurui.yml` are invalid.
  # @api public
  class ConfigurationError < Error; end

  # Raised when required runtime tools or gems (e.g. `rspec-core`) are missing.
  # @api public
  class EnvironmentError < Error; end

  # Raised on unsupported platforms (e.g. environments without POSIX `Process.fork`).
  # @api public
  class UnsupportedPlatformError < Error; end

  autoload :Config,         File.expand_path("hurui/config", __dir__)
  autoload :ConfigLoader,   File.expand_path("hurui/config_loader", __dir__)
  autoload :TargetResolver, File.expand_path("hurui/target_resolver", __dir__)
  autoload :Mutation,       File.expand_path("hurui/mutation", __dir__)
  autoload :MutationResult, File.expand_path("hurui/mutation_result", __dir__)
  autoload :RunReport,      File.expand_path("hurui/run_report", __dir__)
  autoload :Subject,        File.expand_path("hurui/subject", __dir__)
  autoload :Runner,         File.expand_path("hurui/runner", __dir__)
  autoload :CLI,            File.expand_path("hurui/cli", __dir__)
  autoload :RakeTask,       File.expand_path("hurui/rake_task", __dir__)
  autoload :Cache,          File.expand_path("hurui/cache", __dir__)

  autoload :IPC,              File.expand_path("hurui/ipc", __dir__)
  autoload :Logger,           File.expand_path("hurui/logger", __dir__)
  autoload :GitDiff,          File.expand_path("hurui/git_diff", __dir__)
  autoload :SourceIndex,      File.expand_path("hurui/source_index", __dir__)
  autoload :SubjectExtractor, File.expand_path("hurui/subject_extractor", __dir__)
  autoload :Mutator,          File.expand_path("hurui/mutator", __dir__)
  autoload :Schemata,         File.expand_path("hurui/schemata", __dir__)
  autoload :Sorbet,           File.expand_path("hurui/sorbet", __dir__)
  autoload :SpecResolver,     File.expand_path("hurui/spec_resolver", __dir__)
  autoload :CoverageTracker,  File.expand_path("hurui/coverage_tracker", __dir__)
  autoload :RspecRunner,      File.expand_path("hurui/rspec_runner", __dir__)
  autoload :DbIsolation,      File.expand_path("hurui/db_isolation", __dir__)
  autoload :WorkerPool,       File.expand_path("hurui/worker_pool", __dir__)
  autoload :Suggestion,       File.expand_path("hurui/suggestion", __dir__)

  module Integration
    autoload :Base, File.expand_path("hurui/integration/base", __dir__)
  end

  module Rspec
    autoload :ExampleExecutor, File.expand_path("hurui/rspec/example_executor", __dir__)
  end

  # Built-in and custom reporter registry.
  # @api public
  module Reporter
    autoload :Base,     File.expand_path("hurui/reporter/base", __dir__)
    autoload :Registry, File.expand_path("hurui/reporter/registry", __dir__)
    autoload :Text,     File.expand_path("hurui/reporter/text", __dir__)
    autoload :Json,     File.expand_path("hurui/reporter/json", __dir__)
    autoload :Html,     File.expand_path("hurui/reporter/html", __dir__)
    autoload :Github,   File.expand_path("hurui/reporter/github", __dir__)

    def self.register(name, klass)
      Registry.register(name, klass)
    end

    def self.fetch(name, config:)
      Registry.fetch(name, config: config)
    end

    def self.formats
      Registry.formats
    end
  end

  class << self
    # Runs mutation testing programmatically and returns a {Hurui::RunReport}.
    #
    # @api public
    # @param config [Hurui::Config, nil] optional pre-built Config object
    # @param stderr [IO] diagnostic output stream
    # @param options [Hash] Config options when `config` is not passed
    # @return [Hurui::RunReport]
    def run(config = nil, stderr: $stderr, integration: nil, **)
      cfg = config || Config.new(**)
      Runner.new(config: cfg, stderr: stderr, integration: integration).call
    end

    # Extracts method subjects matching the given configuration.
    #
    # @api public
    # @return [Array<Hurui::Subject>]
    def subjects(config = nil, stderr: $stderr, **)
      cfg = config || Config.new(**)
      Runner.new(config: cfg, stderr: stderr).extract_subjects
    end

    # Registers a custom reporter class for use with `--format NAME` or `format: :name`.
    #
    # @api public
    def register_reporter(name, klass)
      Reporter.register(name, klass)
    end

    # Returns all registered reporter format names.
    #
    # @api public
    def reporters
      Reporter.formats
    end

    # Returns all built-in and registered custom mutation operator names.
    #
    # @api public
    def operators
      Mutator.operator_names
    end

    # Registers a custom mutation operator callable or block.
    #
    # @api public
    def register_operator(name, callable = nil, &)
      Mutator.register_operator(name, callable, &)
    end

    # Unregisters a previously registered custom mutation operator.
    #
    # @api public
    def unregister_operator(name)
      Mutator.unregister_operator(name)
    end
  end
end
