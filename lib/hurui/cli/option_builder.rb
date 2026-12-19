# frozen_string_literal: true

require "optparse"

module Hurui
  class CLI
    # Builds OptionParsers for `hurui run` and `hurui subjects`.
    #
    # @api private
    class OptionBuilder
      State = Struct.new(
        :opts_hash, :mutation, :specs, :reporting, :timeout, :database, :cache,
        :spec_files, :exclude_patterns, :skip_sites, :targets,
        :enable_ops, :disable_ops, :requires, :formats, :flags,
        keyword_init: true
      )

      def self.new_state
        State.new(
          opts_hash: {}, mutation: {}, specs: {}, reporting: {}, timeout: {}, database: {}, cache: {},
          spec_files: [], exclude_patterns: [], skip_sites: [], targets: [],
          enable_ops: [], disable_ops: [], requires: [], formats: [],
          flags: { read_stdin: false, early_exit: nil, config_file: nil, skip_config_file: false }
        )
      end

      def initialize(state, banner: nil)
        @state = state
        @banner = banner || "Usage: hurui [run|subjects|operators|init|cache|version|help] [options] [files...]"
      end

      def build
        OptionParser.new do |opts|
          opts.banner = @banner
          opts.separator ""
          opts.separator "Commands: run (default), subjects, operators, init, cache clear|prune, version, help"
          opts.separator "Line-range targeting: app/models/order.rb:15-30, app/models/order.rb:15"
          opts.separator ""
          opts.separator "Options:"

          register_execution_options(opts)
          register_database_and_cache_options(opts)
          register_targeting_options(opts)
          register_mutation_options(opts)
          register_output_options(opts)
        end
      end

      def build_for_subjects
        OptionParser.new do |opts|
          opts.banner = @banner
          opts.separator ""
          opts.separator "Line-range targeting: app/models/order.rb:15-30, app/models/order.rb:15"
          opts.separator ""
          opts.separator "Options:"

          register_subject_options(opts)
        end
      end

      private

      def register_subject_options(opts)
        hash = @state.opts_hash
        opts.on("-c", "--config FILE", "Path to YAML configuration file (default: .hurui.yml)") { |val| @state.flags[:config_file] = val }
        opts.on("--no-config", "Ignore .hurui.yml / config/hurui.yml") { @state.flags[:skip_config_file] = true }
        opts.on("-r", "--require PATH", "Require Ruby file or gem before loading config (repeatable)") { |val| @state.requires << val }
        opts.on("--since REF", "Inspect only lines changed since Git REF (e.g. origin/main)") { |val| hash[:since] = val }
        opts.on("--exclude PATTERNS", Array, "Exclude target file globs (comma-separated; repeatable)") { |val| @state.exclude_patterns.concat(val) }
        opts.on("--target EXPR", "Filter subjects (Foo#bar, Foo., Foo*, source:glob; repeatable)") { |val| @state.targets << val }
        opts.on("-f", "--format FMT", "Output format: text, json (supports FMT:FILE; repeatable)") { |val| @state.formats << val }
        opts.on("--output FILE", "Write output to FILE instead of stdout") { |val| hash[:output] = val }
        opts.on("--stdin", "Read target file paths from stdin") { @state.flags[:read_stdin] = true }
        opts.on("--[no-]debug", "Emit diagnostic warnings for troubleshooting") { |val| hash[:debug] = val }
        opts.on("-q", "--[no-]quiet", "Suppress summary footer") { |val| hash[:quiet] = val }
        opts.on("-V", "--version", "Show version") { @state.flags[:early_exit] = :version }
        opts.on("-h", "--help", "Show this help") { @state.flags[:early_exit] = :help }
      end

      def register_execution_options(opts)
        hash = @state.opts_hash
        opts.on("-c", "--config FILE", "Path to YAML configuration file (default: .hurui.yml)") { |val| @state.flags[:config_file] = val }
        opts.on("--no-config", "Ignore .hurui.yml / config/hurui.yml") { @state.flags[:skip_config_file] = true }
        opts.on("-r", "--require PATH", "Require Ruby file or gem before loading config (repeatable)") { |val| @state.requires << val }
        opts.on("--integration NAME", "Test framework integration (default: rspec)") { |val| hash[:integration] = val.to_sym }
        opts.on("-j", "--jobs N", Integer, "Parallel Zygote workers (default: auto up to #{Support::Platform::DEFAULT_MAX_AUTO_JOBS})") { |val| hash[:jobs] = val }
        opts.on("-t", "--timeout SEC", Float, "Per-mutation fixed timeout in seconds") { |val| @state.timeout[:seconds] = val }
        opts.on("--timeout-factor K", Float, "Adaptive timeout multiplier (default: 10)") { |val| @state.timeout[:factor] = val }
        opts.on("--baseline-timeout SEC", Float, "Baseline suite timeout in seconds (default: 300 or 10x --timeout)") { |val| @state.timeout[:baseline_seconds] = val }
        opts.on("--preload FILE", "Preload helper before forking (auto-detects rails_helper/spec_helper)") { |val| @state.specs[:preload] = val }
        opts.on("--no-preload", "Disable preload") { @state.specs[:preload] = false }
        opts.on("--[no-]baseline", "Run baseline check, coverage collection, and timing before mutating (default: on)") { |val| hash[:baseline] = val }
      end

      def register_database_and_cache_options(opts)
        opts.on("--[no-]copy-worker-databases", "Give each worker an isolated DB clone (SQLite/PostgreSQL/MySQL; default: on)") { |val| @state.database[:copy_workers] = val }
        opts.on("--pg-maintenance-db NAME", "PostgreSQL maintenance database for cloning/dropping (default: postgres)") { |val| @state.database[:pg_maintenance_db] = val }
        opts.on("--sqlite-tmp-dir DIR", "Directory for cloned SQLite worker database files") { |val| @state.database[:sqlite_tmp_dir] = val }
        opts.on("--[no-]incremental", "Cache per-method verdicts under cache.dir") { |val| @state.cache[:enabled] = val }
        opts.on("--cache-dir DIR", "Directory for incremental verdict cache (default: .hurui/cache)") { |val| @state.cache[:dir] = val }
      end

      def register_targeting_options(opts)
        hash = @state.opts_hash
        opts.on("--since REF", "Mutate only lines changed since Git REF (e.g. origin/main)") { |val| hash[:since] = val }
        opts.on("--exclude PATTERNS", Array, "Exclude target file globs (comma-separated; repeatable)") { |val| @state.exclude_patterns.concat(val) }
        opts.on("--target EXPR", "Filter subjects (Foo#bar, Foo., Foo*, source:glob; repeatable)") { |val| @state.targets << val }
        opts.on("--spec FILES", Array, "Explicit RSpec files (comma-separated; repeatable)") { |val| @state.spec_files.concat(val) }
        opts.on("--spec-dir DIR", "Include all *_spec.rb under DIR") { |val| @state.spec_files << val }
        opts.on("--spec-pattern GLOB", "Filter resolved spec files by glob") { |val| @state.specs[:pattern] = val }
        opts.on("--[no-]fallback-full-suite", "Fall back to all spec/**/*_spec.rb when unresolved") { |val| @state.specs[:fallback_full_suite] = val }
      end

      def register_mutation_options(opts)
        opts.on("--profile NAME", "Operator profile: default, light") { |val| @state.mutation[:profile] = val.to_sym }
        opts.on("--light", "Shortcut for --profile light (smaller, low-noise operator set)") { @state.mutation[:profile] = :light }
        opts.on("--enable-operators LIST", Array, "Run only specified mutation operators (comma-separated; repeatable)") { |val| @state.enable_ops.concat(val) }
        opts.on("--disable-operators LIST", Array, "Disable specific mutation operators (comma-separated; repeatable)") { |val| @state.disable_ops.concat(val) }
        opts.on("--skip-sites LIST", Array, "Skip noisy sites: logging,debug_output,error_messages,requires,heredocs (repeatable)") { |val| @state.skip_sites.concat(val) }
        opts.on("--[no-]skip-uncovered", "Skip uncovered lines without executing specs (default: on)") { |val| @state.mutation[:skip_uncovered] = val }
        opts.on("--[no-]probe-first", "Run method-body raise probe first to skip untested methods") { |val| @state.mutation[:probe_first] = val }
      end

      def register_output_options(opts)
        hash = @state.opts_hash
        opts.on("-f", "--format FMT", "Output format: #{Reporter.formats.join(", ")} (supports FMT:FILE; repeatable)") { |val| @state.formats << val }
        opts.on("--output FILE", "Write report to FILE instead of stdout") { |val| hash[:output] = val }
        opts.on("--min-score FLOAT", Float, "Minimum mutation score (0.0..1.0) to pass") { |val| hash[:min_score] = val }
        opts.on("--fail-fast [N]", Integer, "Stop and fail after N surviving mutants (default: 1)") { |val| hash[:fail_fast] = val || 1 }
        opts.on("--[no-]suggest-tests", "Include RSpec test suggestions for surviving/uncovered mutations") { |val| @state.reporting[:suggest_tests] = val }
        opts.on("--[no-]progress", "Show or disable progress indicator") { |val| @state.reporting[:progress] = val }
        opts.on("--[no-]color", "Force ANSI colors on or off (default: auto; respects NO_COLOR)") { |val| @state.reporting[:color] = val }
        opts.on("--stdin", "Read target file paths from stdin") { @state.flags[:read_stdin] = true }
        opts.on("--[no-]include-killed", "Include killed mutations in text, JSON, and HTML reports") { |val| @state.reporting[:include_killed] = val }
        opts.on("--[no-]debug", "Emit diagnostic warnings and worker stdout/stderr for troubleshooting") { |val| hash[:debug] = val }
        opts.on("-q", "--[no-]quiet", "Suppress non-error text output") { |val| hash[:quiet] = val }
        opts.on("-V", "--version", "Show version") { @state.flags[:early_exit] = :version }
        opts.on("-h", "--help", "Show this help") { @state.flags[:early_exit] = :help }
      end
    end
  end
end
