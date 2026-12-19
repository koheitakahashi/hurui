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

  # Raised when a specified target source file cannot be found.
  # @api public
  class TargetNotFoundError < Error; end

  # Raised when a Git command (e.g. `git diff` for `--since`) fails.
  # @api public
  class GitError < Error; end

  autoload :Config,         File.expand_path("hurui/config", __dir__)
  autoload :ConfigLoader,   File.expand_path("hurui/config_loader", __dir__)
  autoload :PluginLoader,   File.expand_path("hurui/plugin_loader", __dir__)
  autoload :TargetResolver, File.expand_path("hurui/target_resolver", __dir__)
  autoload :Mutation,       File.expand_path("hurui/mutation", __dir__)
  autoload :MutationResult, File.expand_path("hurui/mutation_result", __dir__)
  autoload :RunReport,      File.expand_path("hurui/run_report", __dir__)
  autoload :Subject,        File.expand_path("hurui/subject", __dir__)
  autoload :Runner,         File.expand_path("hurui/runner", __dir__)
  autoload :CLI,            File.expand_path("hurui/cli", __dir__)
  autoload :Cache,          File.expand_path("hurui/cache", __dir__)
  autoload :Mutator,        File.expand_path("hurui/mutator", __dir__)
  autoload :Schemata,       File.expand_path("hurui/schemata", __dir__)

  # Built-in and custom test-framework integrations.
  # @api public
  module Integration
    autoload :Base,            File.expand_path("hurui/integration/base", __dir__)
    autoload :Registry,        File.expand_path("hurui/integration/registry", __dir__)
    autoload :MutationOutcome, File.expand_path("hurui/integration/base", __dir__)
    autoload :Rspec,           File.expand_path("hurui/integration/rspec", __dir__)

    def self.register(name, klass)
      Registry.register(name, klass)
    end

    def self.unregister(name)
      Registry.unregister(name)
    end

    def self.names
      Registry.names
    end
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

    def self.unregister(name)
      Registry.unregister(name)
    end

    def self.fetch(name, config:)
      Registry.fetch(name, config: config)
    end

    def self.formats
      Registry.formats
    end
  end

  # Source parsing, line indexing, diff extraction, and spec resolution.
  # @api private
  module Source
    autoload :Index,            File.expand_path("hurui/source/index", __dir__)
    autoload :Splice,           File.expand_path("hurui/source/splice", __dir__)
    autoload :SubjectExtractor, File.expand_path("hurui/source/subject_extractor", __dir__)
    autoload :ExtractedSubject, File.expand_path("hurui/source/extracted_subject", __dir__)
    autoload :GitDiff,          File.expand_path("hurui/source/git_diff", __dir__)
    autoload :SpecResolver,     File.expand_path("hurui/source/spec_resolver", __dir__)
  end

  # Persistent Zygote worker pool, IPC, and database isolation.
  # @api private
  module Worker
    autoload :Pool,           File.expand_path("hurui/worker/pool", __dir__)
    autoload :ProcessControl, File.expand_path("hurui/worker/process_control", __dir__)
    autoload :IPC,            File.expand_path("hurui/worker/ipc", __dir__)
    autoload :DbIsolation,    File.expand_path("hurui/worker/db_isolation", __dir__)
  end

  # Internal logging, path, and platform helpers.
  # @api private
  module Support
    autoload :Logger,    File.expand_path("hurui/support/logger", __dir__)
    autoload :PathUtils, File.expand_path("hurui/support/path_utils", __dir__)
    autoload :Platform,  File.expand_path("hurui/support/platform", __dir__)
  end

  class << self
    # Runs mutation testing programmatically and returns a {Hurui::RunReport}.
    #
    # Note: In-process execution mutates process-global Ruby/RSpec state (`RSpec.world`,
    # `Coverage`, `$__hurui_m`, `$VERBOSE`, and `ENV["TEST_ENV_NUMBER"]`) and is not
    # thread-safe. While added `$LOAD_PATH` entries, `Coverage` suspension, and context hooks
    # are cleaned up on completion, prefer subprocess execution (CLI or {Hurui::RakeTask} with
    # `in_process = false`) when invoking Hurui from an existing test or application process.
    #
    # @api public
    # @param config [Hurui::Config, String, Array<String>, nil] Config object, target path(s), or nil
    # @param stderr [IO] diagnostic output stream
    # @param integration [Hurui::Integration::Base, Symbol, String, nil] optional custom test-framework integration
    # @param listener [Object, nil] optional progress listener
    # @param on_progress [Proc, nil] optional progress callback
    # @param isolation [Object, nil] optional database isolation strategy
    # @param options [Hash] Config options (merged via {Config#with} when `config` is a {Config})
    # @return [Hurui::RunReport]
    def run(config = nil, stderr: $stderr, integration: nil, listener: nil, on_progress: nil, isolation: nil, **options)
      if integration.is_a?(Symbol) || integration.is_a?(String)
        options = options.merge(integration: integration)
        integration = nil
      end
      cfg = coerce_config(config, **options)
      Runner.new(
        config: cfg,
        stderr: stderr,
        integration: integration,
        listener: listener,
        on_progress: on_progress,
        isolation: isolation
      ).call
    end

    # Extracts method subjects matching the given configuration.
    #
    # @api public
    # @param config [Hurui::Config, String, Array<String>, nil] Config object, target path(s), or nil
    # @param stderr [IO] diagnostic output stream
    # @param options [Hash] Config options
    # @return [Array<Hurui::Subject>]
    def subjects(config = nil, stderr: $stderr, **)
      cfg = coerce_config(config, **)
      Runner.new(config: cfg, stderr: stderr).extract_subjects
    end

    # Registers a custom reporter class for use with `--format NAME` or `reporting: { format: :name }`.
    #
    # @api public
    def register_reporter(name, klass)
      Reporter.register(name, klass)
    end

    # Unregisters a previously registered custom reporter.
    #
    # @api public
    def unregister_reporter(name)
      Reporter.unregister(name)
    end

    # Returns all registered reporter format names.
    #
    # @api public
    def reporters
      Reporter.formats
    end

    # Registers a custom test-framework integration class for use with `--integration NAME`.
    #
    # @api public
    def register_integration(name, klass)
      Integration.register(name, klass)
    end

    # Unregisters a previously registered custom integration.
    #
    # @api public
    def unregister_integration(name)
      Integration.unregister(name)
    end

    # Returns all registered integration names.
    #
    # @api public
    def integrations
      Integration.names
    end

    # Returns all built-in and registered custom mutation operator names.
    #
    # @api public
    def operators
      Mutator.operator_names
    end

    # Registers a custom mutation operator callable or block with optional metadata.
    #
    # @api public
    def register_operator(name, callable = nil, description: "", light: true, suggestion_hint: nil, &)
      Mutator.register_operator(name, callable, description: description, light: light, suggestion_hint: suggestion_hint, &)
    end

    # Unregisters a previously registered custom mutation operator.
    #
    # @api public
    def unregister_operator(name)
      Mutator.unregister_operator(name)
    end

    private

    def coerce_config(config, **options)
      unless config.nil? || config.is_a?(Config) || config.is_a?(String) || config.is_a?(Array)
        raise ArgumentError, "Expected Hurui::Config, String, Array, or nil; got #{config.class}"
      end

      load_inline_plugins!(config, options)
      cfg = case config
            when Config
              options.empty? ? config : config.with(**options)
            when String, Array
              Config.new(target_files: Array(config), **options)
            else
              Config.new(**options)
            end
      PluginLoader.load!(cfg.require, root: cfg.root) unless cfg.require.empty?
      cfg
    end

    def load_inline_plugins!(config, options)
      entries = options[:require]
      return if entries.nil?

      Config.validate_option_keys!(options)
      root = if options.key?(:root)
               options[:root]
             elsif config.is_a?(Config)
               config.root
             end
      Config.validate_pre_plugin_options!(root: root, require: entries)
      effective_root = root ? File.expand_path(root) : nil
      PluginLoader.load!(entries, root: effective_root)
    end
  end
end

require_relative "hurui/railtie" if defined?(Rails::Railtie)
