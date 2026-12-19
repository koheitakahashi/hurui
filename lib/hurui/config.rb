# frozen_string_literal: true

require "etc"
require_relative "config/coercion"

module Hurui
  # Deeply immutable configuration object for a Hurui mutation testing run.
  #
  # Use {Config.new} for programmatic configuration (does not implicitly read `.hurui.yml`
  # or resolve targets/Git diffs; any explicitly specified `require:` plugins are still
  # required prior to validation), or {Config.load} to load and merge `.hurui.yml` / `config/hurui.yml`.
  #
  # @api public
  class Config
    include Coercion

    OutputTarget = Data.define(:format, :output)

    CONFIG_FILES = ConfigLoader::DEFAULT_FILES
    VALID_FORMATS = Reporter::Registry::BUILTINS.keys.freeze
    VALID_PROFILES = %i[default light].freeze
    VALID_SKIP_SITES = %i[logging debug_output error_messages requires].freeze
    ADDITIVE_ARRAY_KEYS = %i[exclude skip_sites disable_operators require].freeze

    DEFAULTS = {
      root: nil,
      require: [].freeze,
      target_files: [].freeze,
      exclude: [].freeze,
      git_exclude: nil,
      spec_files: [].freeze,
      spec_mappings: {}.freeze,
      spec_pattern: nil,
      since: nil,
      targets: [].freeze,
      preload: nil,
      jobs: nil,
      timeout: nil,
      timeout_factor: 10.0,
      timeout_floor: 10.0,
      timeout_ceiling: 60.0,
      format: :text,
      formats: nil,
      output: nil,
      min_score: 0.0,
      fail_fast: nil,
      profile: :default,
      enable_operators: [].freeze,
      disable_operators: [].freeze,
      skip_uncovered: true,
      skip_heredoc_literals: false,
      skip_sites: [].freeze,
      probe_first: false,
      incremental: false,
      cache_dir: ".hurui/cache",
      baseline: true,
      stop_on_kill: true,
      fallback_to_full_suite: false,
      copy_worker_databases: true,
      pg_maintenance_db: "postgres",
      sqlite_tmp_dir: nil,
      suggest_tests: false,
      progress: true,
      color: :auto,
      line_ranges: {}.freeze,
      include_killed: false,
      debug: false,
      quiet: false
    }.freeze

    KNOWN_KEYS = (DEFAULTS.keys + ConfigLoader::KEY_ALIASES.keys + %i[config_file skip_config_file]).freeze

    attr_reader :root, :require, :target_files, :exclude, :git_exclude, :spec_files, :spec_mappings,
                :spec_pattern, :since, :targets, :preload, :jobs, :timeout,
                :timeout_factor, :timeout_floor, :timeout_ceiling,
                :format, :formats, :output, :min_score, :fail_fast, :profile,
                :enable_operators, :disable_operators,
                :skip_uncovered, :skip_heredoc_literals, :skip_sites,
                :probe_first, :incremental, :cache_dir, :baseline,
                :stop_on_kill, :fallback_to_full_suite, :copy_worker_databases,
                :pg_maintenance_db, :sqlite_tmp_dir,
                :suggest_tests, :progress, :color, :line_ranges,
                :include_killed, :verbose, :debug, :quiet, :config_file

    # Loads `.hurui.yml` / `config/hurui.yml` (or an explicit `config_file`) and merges overrides.
    #
    # @api public
    def self.load(config_file = nil, **options)
      validate_option_keys!(options)
      explicit_path = config_file || options.delete(:config_file)
      skip_config = options.delete(:skip_config_file)
      root = options[:root] ? File.expand_path(options[:root].to_s) : nil

      file_opts = skip_config ? {} : ConfigLoader.load(explicit_path, root: root)
      validate_option_keys!(file_opts, source: explicit_path || "config file")
      merged = merge_option_hashes(file_opts, options)
      merged[:config_file] = explicit_path if explicit_path
      new(**merged)
    end

    def self.validate_option_keys!(opts, source: "options")
      unknown = opts.keys.map(&:to_sym) - KNOWN_KEYS
      return if unknown.empty?

      raise ConfigurationError, "Unknown configuration key(s) in #{source}: #{unknown.join(", ")}"
    end

    def self.merge_option_hashes(file_opts, cli_opts)
      merged = {}
      file_opts.each do |raw_key, val|
        next if val.nil?

        key = ConfigLoader::KEY_ALIASES.fetch(raw_key.to_sym, raw_key.to_sym)
        merged[key] = val
      end
      cli_opts.each do |raw_key, val|
        key = ConfigLoader::KEY_ALIASES.fetch(raw_key.to_sym, raw_key.to_sym)
        if val.nil?
          merged.delete(:output) if key == :output
          next
        end

        merged[key] = if ADDITIVE_ARRAY_KEYS.include?(key) && !Array(merged[key]).empty?
                        (Array(merged[key]) + Array(val)).uniq
                      else
                        val
                      end
      end
      merged.delete(:formats) if cli_opts.key?(:format) && !cli_opts[:format].nil? && cli_opts[:formats].nil?
      merged
    end

    def self.darwin_perf_cores
      return @darwin_perf_cores if defined?(@darwin_perf_cores)

      @darwin_perf_cores = begin
        out = IO.popen(["/usr/sbin/sysctl", "-n", "hw.perflevel0.physicalcpu"], err: File::NULL, &:read)
        Integer(out.to_s.strip, exception: false)
      rescue StandardError
        nil
      end
    end

    def initialize(**options)
      self.class.validate_option_keys!(options)
      options.delete(:skip_config_file)
      @config_file = options.delete(:config_file)
      merged = apply_defaults(options)
      @root = merged[:root] ? File.expand_path(merged[:root].to_s).freeze : nil

      assign_attributes!(merged)
      load_required_plugins!
      validate_values!
      freeze
    end

    # Returns a new immutable {Config} with the given overrides applied.
    #
    # @api public
    def with(**overrides)
      self.class.validate_option_keys!(overrides)
      base = to_h
      base[:jobs] = @raw_jobs
      base[:config_file] = @config_file if @config_file
      overrides.each do |raw_key, val|
        key = ConfigLoader::KEY_ALIASES.fetch(raw_key.to_sym, raw_key.to_sym)
        base[key] = val
      end
      base[:formats] = nil if overrides.key?(:format) && !overrides.key?(:formats)
      self.class.new(**base)
    end

    # Returns a plain Hash representation of all canonical configuration attributes.
    #
    # @api public
    def to_h
      {
        root: @root, require: @require, target_files: @target_files, exclude: @exclude, git_exclude: @git_exclude,
        spec_files: @spec_files, spec_mappings: @spec_mappings, spec_pattern: @spec_pattern,
        since: @since, targets: @targets, preload: @preload, jobs: @jobs, timeout: @timeout,
        timeout_factor: @timeout_factor, timeout_floor: @timeout_floor, timeout_ceiling: @timeout_ceiling,
        format: @format, formats: @formats, output: @output, min_score: @min_score, fail_fast: @fail_fast,
        profile: @profile, enable_operators: @enable_operators, disable_operators: @disable_operators,
        skip_uncovered: @skip_uncovered, skip_heredoc_literals: @skip_heredoc_literals,
        skip_sites: @skip_sites, probe_first: @probe_first, incremental: @incremental,
        cache_dir: @cache_dir, baseline: @baseline, stop_on_kill: @stop_on_kill,
        fallback_to_full_suite: @fallback_to_full_suite, copy_worker_databases: @copy_worker_databases,
        pg_maintenance_db: @pg_maintenance_db, sqlite_tmp_dir: @sqlite_tmp_dir,
        suggest_tests: @suggest_tests, progress: @progress, color: @color,
        line_ranges: @line_ranges, include_killed: @include_killed, debug: @debug, quiet: @quiet
      }
    end

    # Resolves directories, `file:line-range` specs, `--since` diffs, and `--exclude` filters on demand.
    #
    # @api public
    def resolve_targets
      TargetResolver.resolve(
        entries: @target_files,
        line_ranges: @line_ranges,
        since: @since,
        exclude: @exclude,
        git_exclude: @git_exclude,
        root: @root
      )
    end

    # Returns the list of {OutputTarget} destinations configured for reporting.
    #
    # @api public
    def output_targets
      return [OutputTarget.new(format: @format, output: @output)] if @formats.nil? || @formats.empty?
      return [OutputTarget.new(format: @formats.first.format, output: @output)] if @formats.length == 1 && @formats.first.output.nil? && @output

      @formats
    end

    def target = @targets.first
    def light? = @profile == :light
    def strict? = !light?
    def skip_uncovered? = @skip_uncovered
    def skip_heredoc_literals? = @skip_heredoc_literals
    def probe_first? = @probe_first
    def incremental? = @incremental
    def baseline? = @baseline
    def stop_on_kill? = @stop_on_kill
    def fallback_to_full_suite? = @fallback_to_full_suite
    def copy_worker_databases? = @copy_worker_databases
    def suggest_tests? = @suggest_tests
    def progress? = @progress && !@quiet
    def include_killed? = @include_killed
    def verbose? = @include_killed
    def debug? = @debug
    def quiet? = @quiet
    def json? = @format == :json
    def html? = @format == :html
    def github? = @format == :github
    def text? = @format == :text

    def color?(io: $stdout)
      return false if @color == false
      return true if @color == true
      return false if ENV.key?("NO_COLOR") && !ENV["NO_COLOR"].empty?

      io.respond_to?(:tty?) && io.tty?
    end

    def excluded_path?(path)
      return false if @exclude.empty?

      TargetResolver.new(root: @root).excluded_path?(path, @exclude)
    end

    def effective_preload
      return nil if @preload == false
      return resolve_in_root(@preload) if @preload

      %w[spec/rails_helper.rb spec/spec_helper.rb]
        .map { |path| resolve_in_root(path) }
        .find { |path| File.exist?(path) }
    end

    def effective_timeout(baseline_sec = nil, worker_count: 1)
      return @timeout if @timeout&.positive?

      contention = worker_count > 1 ? (1.0 + ((worker_count - 1) * 0.25)) : 1.0
      floor = [@timeout_floor * [contention, 2.0].min, @timeout_ceiling].min
      return floor unless baseline_sec&.positive?

      computed = baseline_sec * @timeout_factor * contention
      computed.clamp(floor, @timeout_ceiling)
    end

    def subject_matches_target?(subject)
      return true if @targets.empty?

      @targets.any? { |expr| match_single_target?(subject, expr) }
    end

    def resolve_in_root(path)
      PathUtils.resolve_in_root(path, root: @root)
    end

    private

    def apply_defaults(options)
      merged = DEFAULTS.dup
      options.each do |raw_key, val|
        next if val.nil?

        key = ConfigLoader::KEY_ALIASES.fetch(raw_key.to_sym, raw_key.to_sym)
        merged[key] = val
      end
      merged
    end

    def assign_attributes!(merged)
      assign_target_attrs!(merged)
      assign_execution_attrs!(merged)
      assign_feature_flags!(merged)
    end

    def assign_target_attrs!(merged)
      @require = freeze_string_list(merged[:require])
      @target_files = freeze_string_list(merged[:target_files])
      @exclude = freeze_string_list(merged[:exclude])
      @git_exclude = merged[:git_exclude] ? Array(merged[:git_exclude]).map { |val| val.to_s.freeze }.freeze : nil
      @spec_files = freeze_string_list(merged[:spec_files])
      @spec_mappings = normalize_mappings(merged[:spec_mappings])
      @spec_pattern = merged[:spec_pattern]&.to_s&.freeze
      @since = merged[:since]&.to_s&.freeze
      @targets = Array(merged[:targets]).map { |val| val.to_s.freeze }.reject(&:empty?).uniq.freeze
      @enable_operators = parse_symbol_list(merged[:enable_operators], key: :enable_operators)
      @disable_operators = parse_symbol_list(merged[:disable_operators], key: :disable_operators)
      @skip_sites = parse_symbol_list(merged[:skip_sites], key: :skip_sites)
      @line_ranges = normalize_line_ranges(merged[:line_ranges])
    end

    def assign_execution_attrs!(merged)
      @preload = merged[:preload] == false ? false : merged[:preload]&.to_s&.freeze
      @raw_jobs = merged[:jobs].nil? ? nil : parse_integer(merged[:jobs], key: :jobs)
      @jobs = resolve_jobs(@raw_jobs)
      @timeout = merged[:timeout].nil? ? nil : parse_float(merged[:timeout], key: :timeout)
      @timeout_factor = parse_float(merged[:timeout_factor], key: :timeout_factor)
      @timeout_floor = parse_float(merged[:timeout_floor], key: :timeout_floor)
      @timeout_ceiling = parse_float(merged[:timeout_ceiling], key: :timeout_ceiling)
      @formats = parse_formats(merged[:formats])
      @format = @formats ? @formats.first.format : parse_symbol(merged[:format], key: :format)
      @output = merged[:output]&.to_s&.freeze
      @min_score = parse_float(merged[:min_score], key: :min_score)
      @fail_fast = merged[:fail_fast].nil? ? nil : parse_integer(merged[:fail_fast], key: :fail_fast)
      @profile = parse_symbol(merged[:profile], key: :profile)
      @cache_dir = merged[:cache_dir].to_s.freeze
      @pg_maintenance_db = merged[:pg_maintenance_db].to_s.freeze
      @sqlite_tmp_dir = merged[:sqlite_tmp_dir]&.to_s&.freeze
      @color = parse_color(merged[:color])
    end

    def assign_feature_flags!(merged)
      @skip_uncovered = parse_boolean(merged[:skip_uncovered], key: :skip_uncovered)
      @skip_heredoc_literals = parse_boolean(merged[:skip_heredoc_literals], key: :skip_heredoc_literals)
      @probe_first = parse_boolean(merged[:probe_first], key: :probe_first)
      @incremental = parse_boolean(merged[:incremental], key: :incremental)
      @baseline = parse_boolean(merged[:baseline], key: :baseline)
      @stop_on_kill = parse_boolean(merged[:stop_on_kill], key: :stop_on_kill)
      @fallback_to_full_suite = parse_boolean(merged[:fallback_to_full_suite], key: :fallback_to_full_suite)
      @copy_worker_databases = parse_boolean(merged[:copy_worker_databases], key: :copy_worker_databases)
      @suggest_tests = parse_boolean(merged[:suggest_tests], key: :suggest_tests)
      @progress = parse_boolean(merged[:progress], key: :progress)
      @include_killed = parse_boolean(merged[:include_killed], key: :include_killed)
      @verbose = @include_killed
      @debug = parse_boolean(merged[:debug], key: :debug)
      @quiet = parse_boolean(merged[:quiet], key: :quiet)
    end

    def validate_values!
      validate_enums!
      validate_numeric_ranges!
      validate_operators!
    end

    def load_required_plugins!
      @require.each do |entry|
        local_candidate = resolve_in_root(entry)
        local_rb = local_candidate.end_with?(".rb") ? local_candidate : "#{local_candidate}.rb"
        if File.file?(local_candidate)
          Kernel.require(File.expand_path(local_candidate))
        elsif File.file?(local_rb)
          Kernel.require(File.expand_path(local_rb))
        else
          Kernel.require(entry)
        end
      rescue LoadError => error
        raise ConfigurationError, "Failed to require plugin '#{entry}': #{error.message}"
      end
    end

    def validate_enums!
      if @output && @formats && (@formats.length > 1 || !@formats.first.output.nil?)
        raise ConfigurationError, "Cannot combine --output with multiple formats or inline FMT:FILE output"
      end

      output_targets.each do |dest|
        next if Reporter::Registry.registered?(dest.format)

        raise ConfigurationError, "Invalid format '#{dest.format}'. Expected one of: #{Reporter::Registry.formats.join(", ")}"
      end
      raise ConfigurationError, "Invalid profile '#{@profile}'. Expected one of: #{VALID_PROFILES.join(", ")}" unless VALID_PROFILES.include?(@profile)

      invalid_sites = @skip_sites - VALID_SKIP_SITES
      return if invalid_sites.empty?

      raise ConfigurationError, "Invalid skip_sites #{invalid_sites.join(", ")}. Expected subset of: #{VALID_SKIP_SITES.join(", ")}"
    end

    def validate_numeric_ranges!
      if @min_score < 0.0 || @min_score > 1.0
        hint = @min_score > 1.0 ? " (use a decimal like #{(@min_score / 100.0).round(2)} for #{@min_score.round(1)}%)" : ""
        raise ConfigurationError, "Invalid min_score '#{@min_score}': must be between 0.0 and 1.0#{hint}"
      end

      raise ConfigurationError, "Invalid jobs '#{@raw_jobs}': must be >= 1" if !@raw_jobs.nil? && @raw_jobs < 1
      raise ConfigurationError, "Invalid fail_fast '#{@fail_fast}': must be >= 1" if !@fail_fast.nil? && @fail_fast < 1
      raise ConfigurationError, "Invalid timeout '#{@timeout}': must be > 0" if !@timeout.nil? && @timeout <= 0.0
      raise ConfigurationError, "Timeout parameters (factor, floor, ceiling) must be > 0" if @timeout_factor <= 0.0 || @timeout_floor <= 0.0 || @timeout_ceiling <= 0.0
      return unless @timeout_floor > @timeout_ceiling

      raise ConfigurationError, "Invalid timeout bounds: timeout_floor (#{@timeout_floor}) cannot exceed timeout_ceiling (#{@timeout_ceiling})"
    end

    def validate_operators!
      known = Mutator::Operators.names
      invalid = (@enable_operators + @disable_operators).uniq - known
      return if invalid.empty?

      raise ConfigurationError, "Unknown mutation operator(s): #{invalid.join(", ")}. Known operators: #{known.join(", ")}"
    end

    def resolve_jobs(value)
      return [value, 1].max if value

      if RUBY_PLATFORM.include?("darwin")
        p_cores = self.class.darwin_perf_cores
        return [p_cores, 1].max if p_cores&.positive?
      end

      [Etc.nprocessors, 1].max
    end
  end
end
