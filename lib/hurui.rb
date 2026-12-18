# frozen_string_literal: true

require_relative "hurui/version"

module Hurui
  class Error < StandardError; end
  class ConfigurationError < Error; end

  autoload :Logger,           File.expand_path("hurui/logger", __dir__)
  autoload :ConfigLoader,     File.expand_path("hurui/config_loader", __dir__)
  autoload :TargetResolver,   File.expand_path("hurui/target_resolver", __dir__)
  autoload :Config,           File.expand_path("hurui/config", __dir__)
  autoload :GitDiff,          File.expand_path("hurui/git_diff", __dir__)
  autoload :SourceIndex,      File.expand_path("hurui/source_index", __dir__)
  autoload :Mutation,         File.expand_path("hurui/mutation", __dir__)
  autoload :MutationResult,   File.expand_path("hurui/mutation_result", __dir__)
  autoload :RunReport,        File.expand_path("hurui/run_report", __dir__)
  autoload :Subject,          File.expand_path("hurui/subject", __dir__)
  autoload :SubjectExtractor, File.expand_path("hurui/subject_extractor", __dir__)
  autoload :Mutator,          File.expand_path("hurui/mutator", __dir__)
  autoload :Cache,            File.expand_path("hurui/cache", __dir__)
  autoload :Schemata,         File.expand_path("hurui/schemata", __dir__)
  autoload :Sorbet,           File.expand_path("hurui/sorbet", __dir__)
  autoload :SpecResolver,     File.expand_path("hurui/spec_resolver", __dir__)
  autoload :RspecRunner,      File.expand_path("hurui/rspec_runner", __dir__)
  autoload :DbIsolation,      File.expand_path("hurui/db_isolation", __dir__)
  autoload :WorkerPool,       File.expand_path("hurui/worker_pool", __dir__)
  autoload :Suggestion,       File.expand_path("hurui/suggestion", __dir__)
  autoload :Runner,           File.expand_path("hurui/runner", __dir__)
  autoload :CLI,              File.expand_path("hurui/cli", __dir__)

  module Reporter
    autoload :Text,   File.expand_path("hurui/reporter/text", __dir__)
    autoload :Json,   File.expand_path("hurui/reporter/json", __dir__)
    autoload :Html,   File.expand_path("hurui/reporter/html", __dir__)
    autoload :Github, File.expand_path("hurui/reporter/github", __dir__)
  end
end
