# typed: strong

# Hand-authored Sorbet / Tapioca type definitions bundled with the `hurui` gem.
# Mirrors `sig/hurui.rbs` for the public Ruby API.

module Hurui
  VERSION = T.let(T.unsafe(nil), ::String)

  ConfigInput = T.type_alias { T.nilable(T.any(::Hurui::Config, ::String, T::Array[::String])) }
  NameLike = T.type_alias { T.any(::Symbol, ::String) }
  LineRanges = T.type_alias { T::Hash[::String, T::Array[T::Range[T.any(::Integer, ::Float)]]] }

  class Error < ::StandardError; end
  class ConfigurationError < ::Hurui::Error; end
  class EnvironmentError < ::Hurui::Error; end
  class UnsupportedPlatformError < ::Hurui::Error; end
  class TargetNotFoundError < ::Hurui::Error; end
  class GitError < ::Hurui::Error; end

  sig do
    params(
      config: ConfigInput,
      stderr: T.untyped,
      integration: T.nilable(::Hurui::Integration::Base),
      options: T.untyped
    ).returns(::Hurui::RunReport)
  end
  def self.run(config = nil, stderr: T.unsafe(nil), integration: nil, **options); end

  sig do
    params(
      config: ConfigInput,
      stderr: T.untyped,
      options: T.untyped
    ).returns(T::Array[::Hurui::Subject])
  end
  def self.subjects(config = nil, stderr: T.unsafe(nil), **options); end

  sig { params(name: NameLike, klass: T.untyped).returns(::Symbol) }
  def self.register_reporter(name, klass); end

  sig { params(name: NameLike).returns(T.untyped) }
  def self.unregister_reporter(name); end

  sig { returns(T::Array[::Symbol]) }
  def self.reporters; end

  sig { returns(T::Array[::Symbol]) }
  def self.operators; end

  sig do
    params(
      name: NameLike,
      callable: T.untyped,
      block: T.nilable(T.proc.params(node: T.untyped, context: ::Hurui::Mutator::Context).void)
    ).returns(::Symbol)
  end
  def self.register_operator(name, callable = nil, &block); end

  sig { params(name: NameLike).returns(T.untyped) }
  def self.unregister_operator(name); end

  class ConfigLoader
    DEFAULT_FILES = T.let(T.unsafe(nil), T::Array[::String])
    KEY_ALIASES = T.let(T.unsafe(nil), T::Hash[::Symbol, ::Symbol])

    sig { params(explicit_path: T.nilable(::String), root: T.nilable(::String)).returns(T::Hash[::Symbol, T.untyped]) }
    def self.load(explicit_path = nil, root: nil); end

    sig { params(root: T.nilable(::String)).void }
    def initialize(root: nil); end

    sig { params(explicit_path: T.nilable(::String)).returns(T::Hash[::Symbol, T.untyped]) }
    def load(explicit_path = nil); end
  end

  class TargetResolver
    class Result < ::Data
      sig { returns(T::Array[::String]) }
      def target_files; end

      sig { returns(LineRanges) }
      def line_ranges; end
    end

    sig do
      params(
        entries: T::Array[::String],
        line_ranges: LineRanges,
        since: T.nilable(::String),
        exclude: T::Array[::String],
        git_exclude: T.nilable(T::Array[::String]),
        root: T.nilable(::String)
      ).returns(::Hurui::TargetResolver::Result)
    end
    def self.resolve(entries:, line_ranges: {}, since: nil, exclude: [], git_exclude: nil, root: nil); end

    sig { params(root: T.nilable(::String)).void }
    def initialize(root: nil); end

    sig do
      params(
        entries: T::Array[::String],
        line_ranges: LineRanges,
        since: T.nilable(::String),
        exclude: T::Array[::String],
        git_exclude: T.nilable(T::Array[::String])
      ).returns(::Hurui::TargetResolver::Result)
    end
    def resolve(entries:, line_ranges: {}, since: nil, exclude: [], git_exclude: nil); end

    sig { params(path: ::String, exclude_patterns: T::Array[::String]).returns(T::Boolean) }
    def excluded_path?(path, exclude_patterns); end
  end

  class Config
    class OutputTarget < ::Data
      sig { returns(::Symbol) }
      def format; end

      sig { returns(T.nilable(::String)) }
      def output; end
    end

    CONFIG_FILES = T.let(T.unsafe(nil), T::Array[::String])
    VALID_FORMATS = T.let(T.unsafe(nil), T::Array[::Symbol])
    VALID_PROFILES = T.let(T.unsafe(nil), T::Array[::Symbol])
    VALID_SKIP_SITES = T.let(T.unsafe(nil), T::Array[::Symbol])
    ADDITIVE_ARRAY_KEYS = T.let(T.unsafe(nil), T::Array[::Symbol])
    DEFAULTS = T.let(T.unsafe(nil), T::Hash[::Symbol, T.untyped])
    KNOWN_KEYS = T.let(T.unsafe(nil), T::Array[::Symbol])

    sig { params(config_file: T.nilable(::String), options: T.untyped).returns(::Hurui::Config) }
    def self.load(config_file = nil, **options); end

    sig { params(options: T.untyped).void }
    def initialize(**options); end

    sig { returns(T.nilable(::String)) }
    def root; end

    sig { returns(T::Array[::String]) }
    def require; end

    sig { returns(T::Array[::String]) }
    def target_files; end

    sig { returns(T::Array[::String]) }
    def exclude; end

    sig { returns(T.nilable(T::Array[::String])) }
    def git_exclude; end

    sig { returns(T::Array[::String]) }
    def spec_files; end

    sig { returns(T::Hash[::String, T::Array[::String]]) }
    def spec_mappings; end

    sig { returns(T.nilable(::String)) }
    def spec_pattern; end

    sig { returns(T.nilable(::String)) }
    def since; end

    sig { returns(T::Array[::String]) }
    def targets; end

    sig { returns(T.nilable(T.any(::String, ::FalseClass))) }
    def preload; end

    sig { returns(::Integer) }
    def jobs; end

    sig { returns(T.nilable(::Float)) }
    def timeout; end

    sig { returns(::Float) }
    def timeout_factor; end

    sig { returns(::Float) }
    def timeout_floor; end

    sig { returns(::Float) }
    def timeout_ceiling; end

    sig { returns(::Symbol) }
    def format; end

    sig { returns(T.nilable(T::Array[::Hurui::Config::OutputTarget])) }
    def formats; end

    sig { returns(T.nilable(::String)) }
    def output; end

    sig { returns(::Float) }
    def min_score; end

    sig { returns(T.nilable(::Integer)) }
    def fail_fast; end

    sig { returns(::Symbol) }
    def profile; end

    sig { returns(T::Array[::Symbol]) }
    def enable_operators; end

    sig { returns(T::Array[::Symbol]) }
    def disable_operators; end

    sig { returns(T::Array[::Symbol]) }
    def skip_sites; end

    sig { returns(::String) }
    def cache_dir; end

    sig { returns(::String) }
    def pg_maintenance_db; end

    sig { returns(T.nilable(::String)) }
    def sqlite_tmp_dir; end

    sig { returns(T.any(T::Boolean, ::Symbol)) }
    def color; end

    sig { returns(LineRanges) }
    def line_ranges; end

    sig { returns(T.nilable(::String)) }
    def config_file; end

    sig { params(overrides: T.untyped).returns(::Hurui::Config) }
    def with(**overrides); end

    sig { returns(T::Hash[::Symbol, T.untyped]) }
    def to_h; end

    sig { returns(::Hurui::TargetResolver::Result) }
    def resolve_targets; end

    sig { returns(T::Array[::Hurui::Config::OutputTarget]) }
    def output_targets; end

    sig { returns(T.nilable(::String)) }
    def target; end

    sig { returns(T::Boolean) }
    def light?; end

    sig { returns(T::Boolean) }
    def strict?; end

    sig { returns(T::Boolean) }
    def skip_uncovered?; end

    sig { returns(T::Boolean) }
    def skip_heredoc_literals?; end

    sig { returns(T::Boolean) }
    def probe_first?; end

    sig { returns(T::Boolean) }
    def incremental?; end

    sig { returns(T::Boolean) }
    def baseline?; end

    sig { returns(T::Boolean) }
    def stop_on_kill?; end

    sig { returns(T::Boolean) }
    def fallback_to_full_suite?; end

    sig { returns(T::Boolean) }
    def copy_worker_databases?; end

    sig { returns(T::Boolean) }
    def suggest_tests?; end

    sig { returns(T::Boolean) }
    def progress?; end

    sig { returns(T::Boolean) }
    def include_killed?; end

    sig { returns(T::Boolean) }
    def verbose?; end

    sig { returns(T::Boolean) }
    def debug?; end

    sig { returns(T::Boolean) }
    def quiet?; end

    sig { returns(T::Boolean) }
    def json?; end

    sig { returns(T::Boolean) }
    def html?; end

    sig { returns(T::Boolean) }
    def github?; end

    sig { returns(T::Boolean) }
    def text?; end

    sig { params(io: T.untyped).returns(T::Boolean) }
    def color?(io: T.unsafe(nil)); end

    sig { params(path: ::String).returns(T::Boolean) }
    def excluded_path?(path); end

    sig { returns(T.nilable(::String)) }
    def effective_preload; end

    sig { params(baseline_sec: T.nilable(::Float), worker_count: ::Integer).returns(::Float) }
    def effective_timeout(baseline_sec = nil, worker_count: 1); end

    sig { params(subject: ::Hurui::Subject).returns(T::Boolean) }
    def subject_matches_target?(subject); end

    sig { params(path: T.nilable(::String)).returns(T.nilable(::String)) }
    def resolve_in_root(path); end
  end

  class Subject
    sig { returns(::String) }
    def file_path; end

    sig { returns(::String) }
    def namespace; end

    sig { returns(::String) }
    def method_name; end

    sig { returns(::Symbol) }
    def visibility; end

    sig { returns(::Integer) }
    def start_line; end

    sig { returns(::Integer) }
    def end_line; end

    sig { returns(T::Array[::Symbol]) }
    def disabled_operators; end

    sig { returns(::String) }
    def name; end

    sig { returns(T::Boolean) }
    def singleton?; end

    sig { returns(T::Boolean) }
    def endless?; end

    sig { returns(T::Boolean) }
    def rescue_clause?; end

    sig { returns(T::Boolean) }
    def empty_body?; end

    sig { returns(T::Range[::Integer]) }
    def line_range; end

    sig { params(new_visibility: ::Symbol).returns(::Hurui::Subject) }
    def update_visibility!(new_visibility); end

    sig { returns(::Hurui::Subject) }
    def strip_ast!; end
  end

  class Mutator
    class Context
      sig { returns(::Hurui::Subject) }
      def subject; end

      sig { returns(::String) }
      def source; end

      sig { returns(::Symbol) }
      def operator; end

      sig do
        params(
          offset: ::Integer,
          length: ::Integer,
          replacement: ::String,
          whole_body: T::Boolean,
          operator: ::Symbol
        ).returns(T.untyped)
      end
      def emit(offset:, length:, replacement:, whole_body: false, operator: T.unsafe(nil)); end

      sig do
        params(
          node: T.untyped,
          replacement: ::String,
          whole_body: T::Boolean,
          operator: ::Symbol
        ).returns(T.untyped)
      end
      def emit_node(node, replacement, whole_body: false, operator: T.unsafe(nil)); end

      sig do
        params(
          location: T.untyped,
          replacement: ::String,
          whole_body: T::Boolean,
          operator: ::Symbol
        ).returns(T.untyped)
      end
      def emit_location(location, replacement, whole_body: false, operator: T.unsafe(nil)); end
    end

    module Operators
      class OperatorSpec < ::Data
        sig { returns(::Symbol) }
        def name; end

        sig { returns(::String) }
        def description; end

        sig { returns(T::Boolean) }
        def light; end

        sig { returns(T::Boolean) }
        def safe_syntax; end

        sig { returns(::String) }
        def suggestion_hint; end
      end

      CATALOG = T.let(T.unsafe(nil), T::Array[::Hurui::Mutator::Operators::OperatorSpec])
      ALL = T.let(T.unsafe(nil), T::Array[::Symbol])
      LIGHT_EXCLUDED = T.let(T.unsafe(nil), T::Array[::Symbol])

      sig { params(name: NameLike).returns(T.nilable(::Hurui::Mutator::Operators::OperatorSpec)) }
      def self.spec_for(name); end

      sig { returns(T::Array[::Symbol]) }
      def self.names; end

      sig do
        params(
          name: NameLike,
          callable: T.untyped,
          block: T.nilable(T.proc.params(node: T.untyped, context: ::Hurui::Mutator::Context).void)
        ).returns(::Symbol)
      end
      def self.register(name, callable = nil, &block); end

      sig { params(name: NameLike).returns(T.untyped) }
      def self.unregister(name); end
    end
  end

  class Mutation < ::Data
    sig { returns(::Integer) }
    def id; end

    sig { returns(::String) }
    def file_path; end

    sig { returns(::String) }
    def subject_name; end

    sig { returns(::Symbol) }
    def operator; end

    sig { returns(::Integer) }
    def offset; end

    sig { returns(::Integer) }
    def length; end

    sig { returns(::String) }
    def replacement; end

    sig { returns(::Integer) }
    def line; end

    sig { returns(::Integer) }
    def end_line; end

    sig { returns(T::Boolean) }
    def whole_body; end

    sig { params(source: ::String).returns(::String) }
    def apply_to(source); end

    sig { params(source_index: T.untyped).returns(::String) }
    def diff(source_index); end

    sig { returns(::String) }
    def location; end
  end

  class MutationResult < ::Data
    sig { returns(::Hurui::Mutation) }
    def mutation; end

    sig { returns(::Symbol) }
    def status; end

    sig { returns(::Float) }
    def duration; end

    sig { returns(T.nilable(::String)) }
    def killing_test; end

    sig { returns(::Integer) }
    def examples_run; end

    sig { returns(T.nilable(::String)) }
    def error_message; end

    sig { returns(T.nilable(::Integer)) }
    def implied_by; end

    sig { returns(T::Boolean) }
    def killed?; end

    sig { returns(T::Boolean) }
    def survived?; end

    sig { returns(T::Boolean) }
    def uncovered?; end

    sig { returns(T::Boolean) }
    def timeout?; end

    sig { returns(T::Boolean) }
    def error?; end

    sig { returns(T::Boolean) }
    def unresolved?; end

    sig { returns(T::Hash[::Symbol, T.untyped]) }
    def to_h; end
  end

  class RunReport
    sig do
      params(
        results: T::Array[::Hurui::MutationResult],
        duration: ::Float,
        phases: T::Hash[::Symbol, ::Float],
        source_indices: T::Hash[::String, T.untyped],
        baseline_failed: T::Boolean,
        baseline_error: T.nilable(::String),
        disabled_count: ::Integer,
        cached_count: ::Integer,
        fail_fast_triggered: T::Boolean,
        min_score: ::Float
      ).void
    end
    def initialize(
      results:,
      duration:,
      phases: {},
      source_indices: {},
      baseline_failed: false,
      baseline_error: nil,
      disabled_count: 0,
      cached_count: 0,
      fail_fast_triggered: false,
      min_score: 0.0
    ); end

    sig { returns(T::Array[::Hurui::MutationResult]) }
    def results; end

    sig { returns(::Float) }
    def duration; end

    sig { returns(T::Hash[::Symbol, ::Float]) }
    def phases; end

    sig { returns(T::Hash[::String, T.untyped]) }
    def source_indices; end

    sig { returns(T::Boolean) }
    def baseline_failed; end

    sig { returns(T.nilable(::String)) }
    def baseline_error; end

    sig { returns(::Integer) }
    def disabled_count; end

    sig { returns(::Integer) }
    def cached_count; end

    sig { returns(T::Boolean) }
    def fail_fast_triggered; end

    sig { returns(::Float) }
    def min_score; end

    sig { returns(::Integer) }
    def total; end

    sig { returns(::Integer) }
    def killed; end

    sig { returns(::Integer) }
    def survived; end

    sig { returns(::Integer) }
    def uncovered; end

    sig { returns(::Integer) }
    def timeouts; end

    sig { returns(::Integer) }
    def errors; end

    sig { returns(::Integer) }
    def unresolved; end

    sig { returns(T::Array[::Hurui::MutationResult]) }
    def survived_results; end

    sig { returns(T::Array[::Hurui::MutationResult]) }
    def uncovered_results; end

    sig { returns(T::Array[::Hurui::MutationResult]) }
    def timeout_results; end

    sig { returns(T::Array[::Hurui::MutationResult]) }
    def error_results; end

    sig { returns(T::Array[::Hurui::MutationResult]) }
    def unresolved_results; end

    sig { returns(T::Array[::Hurui::MutationResult]) }
    def killed_results; end

    sig { returns(::Integer) }
    def denominator; end

    sig { returns(::Float) }
    def score; end

    sig { returns(::Float) }
    def mutations_per_second; end

    sig { params(min_score: ::Float).returns(T::Boolean) }
    def passed?(min_score: T.unsafe(nil)); end

    sig { returns(T::Boolean) }
    def fail_fast_triggered?; end

    sig { returns(T::Boolean) }
    def baseline_failed?; end

    sig { returns(T::Hash[::Symbol, T.untyped]) }
    def to_h; end
  end

  class Runner
    sig do
      params(
        config: ::Hurui::Config,
        stderr: T.untyped,
        integration: T.nilable(::Hurui::Integration::Base)
      ).void
    end
    def initialize(config:, stderr: T.unsafe(nil), integration: nil); end

    sig { returns(T::Array[::Hurui::Subject]) }
    def extract_subjects; end

    sig { returns(::Hurui::RunReport) }
    def call; end
  end

  class CLI
    COMMANDS = T.let(T.unsafe(nil), T::Array[::String])

    sig do
      params(
        argv: T::Array[::String],
        stdout: T.untyped,
        stderr: T.untyped,
        stdin: T.untyped
      ).void
    end
    def initialize(argv, stdout: T.unsafe(nil), stderr: T.unsafe(nil), stdin: T.unsafe(nil)); end

    sig { returns(::Integer) }
    def run; end
  end

  class Cache
    CACHE_SCHEMA_VERSION = T.let(T.unsafe(nil), ::Integer)
    DEFAULT_MAX_ENTRIES = T.let(T.unsafe(nil), ::Integer)

    sig do
      params(
        dir: ::String,
        config: ::Hurui::Config,
        logger: T.untyped,
        max_entries: T.nilable(::Integer)
      ).void
    end
    def initialize(dir:, config:, logger: nil, max_entries: DEFAULT_MAX_ENTRIES); end

    sig { params(subject: ::Hurui::Subject, source: ::String, spec_files: T::Array[::String]).returns(::String) }
    def subject_key(subject, source, spec_files); end

    sig do
      params(
        key: ::String,
        mutations: T::Array[::Hurui::Mutation],
        subject_start_offset: ::Integer
      ).returns(T.nilable(T::Array[::Hurui::MutationResult]))
    end
    def fetch(key, mutations, subject_start_offset: 0); end

    sig do
      params(
        key: ::String,
        results: T::Array[::Hurui::MutationResult],
        subject_start_offset: ::Integer
      ).returns(T.untyped)
    end
    def store(key, results, subject_start_offset: 0); end

    sig { returns(::Integer) }
    def clear!; end

    sig { params(max_entries: T.nilable(::Integer)).returns(::Integer) }
    def prune!(max_entries: T.unsafe(nil)); end
  end

  class RakeTask < ::Rake::TaskLib
    sig { returns(NameLike) }
    def name; end

    sig { params(value: NameLike).returns(NameLike) }
    def name=(value); end

    sig { returns(T::Array[::String]) }
    def options; end

    sig { params(value: T::Array[::String]).returns(T::Array[::String]) }
    def options=(value); end

    sig { returns(T::Boolean) }
    def fail_on_error; end

    sig { params(value: T::Boolean).returns(T::Boolean) }
    def fail_on_error=(value); end

    sig { returns(T::Array[::String]) }
    def ruby_opts; end

    sig { params(value: T::Array[::String]).returns(T::Array[::String]) }
    def ruby_opts=(value); end

    sig { returns(T::Boolean) }
    def verbose; end

    sig { params(value: T::Boolean).returns(T::Boolean) }
    def verbose=(value); end

    sig { returns(T::Boolean) }
    def in_process; end

    sig { params(value: T::Boolean).returns(T::Boolean) }
    def in_process=(value); end

    sig do
      params(
        name: NameLike,
        block: T.nilable(T.proc.params(task: ::Hurui::RakeTask).void)
      ).void
    end
    def initialize(name = :hurui, &block); end
  end

  module Integration
    class MutationOutcome < ::Data
      sig { returns(::Symbol) }
      def status; end

      sig { returns(T.nilable(::String)) }
      def killing_test; end

      sig { returns(::Integer) }
      def examples_run; end

      sig { returns(::Float) }
      def duration; end

      sig { returns(T.nilable(::String)) }
      def error_message; end

      sig { params(key: ::Symbol).returns(T.untyped) }
      def [](key); end
    end

    class Base
      sig { params(spec_files: T::Array[::String]).returns(::Integer) }
      def load_specs(spec_files); end

      sig { params(target_files: T::Array[::String]).returns(T::Boolean) }
      def run_baseline_isolated(target_files:); end

      sig do
        params(
          mutation: ::Hurui::Mutation,
          spec_files: T::Array[::String],
          schemata_active: T::Boolean,
          probe_on_kill: T::Boolean
        ).returns(T.any(::Hurui::Integration::MutationOutcome, T::Hash[::Symbol, T.untyped]))
      end
      def run_mutation(mutation, spec_files:, schemata_active: true, probe_on_kill: true); end

      sig { params(mutation: ::Hurui::Mutation, spec_files: T::Array[::String]).returns(T::Boolean) }
      def covered_mutation?(mutation, spec_files:); end

      sig { returns(T::Boolean) }
      def coverage_available?; end

      sig { returns(::Float) }
      def baseline_duration; end

      sig { returns(T::Array[T::Hash[::Symbol, T.untyped]]) }
      def baseline_failures; end

      sig { returns(T::Array[T.nilable(::Float)]) }
      def example_durations; end

      sig { void }
      def teardown_context_hooks!; end
    end
  end

  module Reporter
    sig { params(name: NameLike, klass: T.untyped).returns(::Symbol) }
    def self.register(name, klass); end

    sig { params(name: NameLike).returns(T.untyped) }
    def self.unregister(name); end

    sig { params(name: NameLike, config: ::Hurui::Config).returns(::Hurui::Reporter::Base) }
    def self.fetch(name, config:); end

    sig { returns(T::Array[::Symbol]) }
    def self.formats; end

    module Registry
      sig { params(name: NameLike, klass: T.untyped).returns(::Symbol) }
      def self.register(name, klass); end

      sig { params(name: NameLike).returns(T.untyped) }
      def self.unregister(name); end

      sig { returns(T::Array[::Symbol]) }
      def self.formats; end

      sig { params(name: NameLike).returns(T::Boolean) }
      def self.registered?(name); end

      sig { params(name: NameLike, config: ::Hurui::Config).returns(::Hurui::Reporter::Base) }
      def self.fetch(name, config:); end
    end

    class Base
      sig { returns(::Hurui::Config) }
      def config; end

      sig { params(config: ::Hurui::Config).void }
      def initialize(config:); end

      sig { params(report: ::Hurui::RunReport, io: T.untyped).returns(::String) }
      def render(report, io: nil); end

      sig { returns(T::Boolean) }
      def structured?; end

      sig { returns(T::Boolean) }
      def quiet_suppressible?; end
    end

    class Text < ::Hurui::Reporter::Base; end
    class Json < ::Hurui::Reporter::Base; end
    class Html < ::Hurui::Reporter::Base; end
    class Github < ::Hurui::Reporter::Base; end
  end
end
