# frozen_string_literal: true

require_relative "config/sections"
require_relative "config/coercion"

module Hurui
  # Pure, deeply immutable configuration value object for a Hurui mutation testing run.
  #
  # Use {Config.new} for pure programmatic construction (zero filesystem, Git, or plugin-loading
  # side effects) or {Config.load} to load `.hurui.yml` / `config/hurui.yml`, require configured
  # plugins via {PluginLoader}, and validate merged overrides.
  #
  # @api public
  class Config
    include Coercion
    extend Coercion::ClassMethods

    CONFIG_FILES = ConfigLoader::DEFAULT_FILES
    VALID_PROFILES = %i[default light].freeze
    VALID_SKIP_SITES = %i[logging debug_output error_messages requires heredocs].freeze

    SECTION_DEFAULTS = {
      mutation: {
        profile: :default,
        enable_operators: [].freeze,
        disable_operators: [].freeze,
        skip_sites: [].freeze,
        skip_uncovered: true,
        probe_first: false
      }.freeze,
      specs: {
        preload: nil,
        mappings: {}.freeze,
        pattern: nil,
        fallback_full_suite: false
      }.freeze,
      reporting: {
        format: :text,
        suggest_tests: false,
        include_killed: false,
        progress: true,
        color: :auto
      }.freeze,
      timeout: {
        seconds: nil,
        factor: 10.0,
        baseline_seconds: nil
      }.freeze,
      database: {
        copy_workers: true,
        pg_maintenance_db: "postgres",
        sqlite_tmp_dir: nil
      }.freeze,
      cache: {
        enabled: false,
        dir: ".hurui/cache"
      }.freeze
    }.freeze

    SECTION_CLASSES = {
      mutation: Mutation,
      specs: Specs,
      reporting: Reporting,
      timeout: Timeout,
      database: Database,
      cache: Cache
    }.freeze

    SECTION_KEYS = SECTION_DEFAULTS.keys.freeze

    TOP_LEVEL_DEFAULTS = {
      root: nil,
      require: [].freeze,
      include: [].freeze,
      exclude: [].freeze,
      min_score: 0.0,
      jobs: nil,
      fail_fast: nil,
      integration: :rspec,
      target_files: [].freeze,
      line_ranges: {}.freeze,
      since: nil,
      targets: [].freeze,
      spec_files: [].freeze,
      baseline: true,
      debug: false,
      quiet: false
    }.freeze

    YAML_KNOWN_KEYS = (TOP_LEVEL_DEFAULTS.keys + SECTION_KEYS).freeze
    KNOWN_KEYS = (YAML_KNOWN_KEYS + %i[output]).freeze
    ADDITIVE_TOP_KEYS = %i[exclude require].freeze
    ADDITIVE_SECTION_KEYS = {
      mutation: %i[skip_sites disable_operators].freeze
    }.freeze

    attr_reader :root, :require, :include, :exclude, :min_score, :jobs, :fail_fast, :integration,
                :target_files, :line_ranges, :since, :targets, :spec_files,
                :baseline, :debug, :quiet,
                :mutation, :specs, :reporting, :timeout, :database, :cache

    # Loads `.hurui.yml` / `config/hurui.yml` (or an explicit `config_file`), loads configured
    # plugins via {PluginLoader}, merges overrides, and returns a validated immutable {Config}.
    #
    # @api public
    def self.load(config_file = nil, skip_config_file: false, **options)
      validate_option_keys!(options)
      validate_root_option!(options[:root])
      root = options[:root] ? File.expand_path(options[:root]) : nil
      file_opts = skip_config_file ? {} : ConfigLoader.load(config_file, root: root)
      validate_option_keys!(file_opts, source: config_file || "config file", allowed: YAML_KNOWN_KEYS)

      merged = merge_option_hashes(file_opts, options)
      validate_pre_plugin_options!(merged)
      effective_root = merged[:root] ? File.expand_path(merged[:root]) : nil
      PluginLoader.load!(merged[:require], root: effective_root) if merged[:require]
      new(**merged)
    end

    def initialize(**options)
      self.class.validate_option_keys!(options)
      output_override = options.delete(:output)
      merged = TOP_LEVEL_DEFAULTS.merge(options)

      assign_top_level!(merged)
      assign_sections!(merged, output_override: output_override)
      validate_values!
      freeze
    end

    # Returns a new immutable {Config} with the given overrides applied (deep-merging sections).
    #
    # @api public
    def with(**overrides)
      self.class.validate_option_keys!(overrides)
      base = to_h
      apply_with_overrides!(base, overrides)
      self.class.new(**base)
    end

    # Returns a plain Hash representation of all canonical configuration attributes.
    # `Config.new(**config.to_h) == config` always holds.
    #
    # @api public
    def to_h
      {
        root: @root,
        require: @require,
        include: @include,
        exclude: @exclude,
        min_score: @min_score,
        jobs: @jobs,
        fail_fast: @fail_fast,
        integration: @integration,
        target_files: @target_files,
        line_ranges: @line_ranges,
        since: @since,
        targets: @targets,
        spec_files: @spec_files,
        baseline: @baseline,
        debug: @debug,
        quiet: @quiet,
        mutation: @mutation.to_config_hash,
        specs: @specs.to_config_hash,
        reporting: @reporting.to_config_hash,
        timeout: @timeout.to_config_hash,
        database: @database.to_config_hash,
        cache: @cache.to_config_hash
      }
    end

    def ==(other)
      other.is_a?(self.class) && to_h == other.to_h
    end
    alias eql? ==

    def hash
      to_h.hash
    end

    # Resolves directories, `file:line-range` specs, `--since` diffs, and `--exclude` filters on demand.
    #
    # @api public
    def resolve_targets
      entries = @target_files.empty? ? @include : @target_files
      TargetResolver.resolve(
        entries: entries,
        line_ranges: @line_ranges,
        since: @since,
        exclude: @exclude,
        root: @root
      )
    end

    # Returns the effective number of parallel workers (auto-detecting CPU cores, capped at
    # {Support::Platform::DEFAULT_MAX_AUTO_JOBS}, when `jobs` is nil; explicit `jobs` values
    # may exceed the auto-detection cap).
    #
    # @api public
    def effective_jobs
      return [@jobs, 1].max if @jobs

      Support::Platform.default_jobs
    end

    # Returns the list of {OutputTarget} destinations configured for reporting.
    #
    # @api public
    def output_targets = @reporting.output_targets

    def baseline? = @baseline
    def debug? = @debug
    def quiet? = @quiet
    def progress? = @reporting.progress? && !@quiet

    def excluded_path?(path)
      TargetResolver.excluded_path?(path, @exclude)
    end

    def effective_preload
      return nil if @specs.preload == false
      return resolve_in_root(@specs.preload) if @specs.preload

      %w[spec/rails_helper.rb spec/spec_helper.rb]
        .map { |path| resolve_in_root(path) }
        .find { |path| File.exist?(path) }
    end

    def effective_timeout(baseline_sec = nil, worker_count: 1)
      @timeout.effective_seconds(baseline_sec, worker_count: worker_count)
    end

    def effective_baseline_timeout
      @timeout.effective_baseline_seconds
    end

    def subject_matches_target?(subject)
      TargetResolver.subject_matches_any?(subject, @targets)
    end

    def resolve_in_root(path)
      Support::PathUtils.resolve_in_root(path, root: @root)
    end

    private

    def apply_with_overrides!(base, overrides)
      reporting_override = overrides[:reporting]
      reporting_sets_format = reporting_override.is_a?(Reporting) ||
                              (reporting_override.is_a?(Hash) &&
                               self.class.symbolize_hash_keys(reporting_override, source: :reporting).key?(:format))

      overrides.each do |raw_key, val|
        key = raw_key.to_sym
        if key == :output
          base[:reporting] = base[:reporting].merge(format: @reporting.format) if !reporting_sets_format && @reporting.formats.length == 1
          base[:output] = val
        elsif SECTION_KEYS.include?(key) && val.is_a?(Hash)
          base[key] = base[key].merge(self.class.symbolize_hash_keys(val, source: key))
        else
          base[key] = val
        end
      end
    end

    def assign_top_level!(merged)
      @root = merged[:root].nil? ? nil : File.expand_path(parse_optional_string(merged[:root], key: :root)).freeze
      @require = freeze_string_list(merged[:require], key: :require)
      @include = freeze_string_list(merged[:include], key: :include)
      @exclude = freeze_string_list(merged[:exclude], key: :exclude)
      @min_score = parse_float(merged[:min_score], key: :min_score)
      @jobs = merged[:jobs].nil? ? nil : parse_integer(merged[:jobs], key: :jobs)
      @fail_fast = merged[:fail_fast].nil? ? nil : parse_integer(merged[:fail_fast], key: :fail_fast)
      @integration = parse_symbol(merged[:integration], key: :integration)
      @target_files = freeze_string_list(merged[:target_files], key: :target_files)
      @line_ranges = normalize_line_ranges(merged[:line_ranges])
      @since = parse_optional_string(merged[:since], key: :since)
      @targets = freeze_string_list(merged[:targets], key: :targets)
      @spec_files = freeze_string_list(merged[:spec_files], key: :spec_files)
      @baseline = parse_boolean(merged[:baseline], key: :baseline)
      @debug = parse_boolean(merged[:debug], key: :debug)
      @quiet = parse_boolean(merged[:quiet], key: :quiet)
    end

    def assign_sections!(merged, output_override:)
      @mutation = build_mutation_section(merged[:mutation])
      @specs = build_specs_section(merged[:specs])
      @reporting = build_reporting_section(merged[:reporting], output_override: output_override)
      @timeout = build_timeout_section(merged[:timeout])
      @database = build_database_section(merged[:database])
      @cache = build_cache_section(merged[:cache])
    end

    def extract_section_hash(section, raw)
      return SECTION_DEFAULTS[section] if raw.nil?

      expected_class = SECTION_CLASSES[section]
      return raw.to_config_hash if raw.is_a?(expected_class)
      raise ConfigurationError, "Invalid #{section} section: expected a Hash or #{expected_class}, got #{raw.class}" unless raw.is_a?(Hash)

      normalized = raw.each_with_object({}) do |(key, val), acc|
        raise ConfigurationError, "Invalid key '#{key.inspect}' in #{section}" unless key.is_a?(String) || key.is_a?(Symbol)

        acc[key.to_sym] = val
      end
      unknown = normalized.keys - SECTION_DEFAULTS[section].keys
      raise ConfigurationError, "Unknown configuration key(s) in #{section}: #{unknown.join(", ")}" unless unknown.empty?

      SECTION_DEFAULTS[section].merge(normalized)
    end

    def build_mutation_section(raw)
      opts = extract_section_hash(:mutation, raw)
      Mutation.new(
        profile: parse_symbol(opts[:profile], key: :"mutation.profile"),
        enable_operators: parse_symbol_list(opts[:enable_operators], key: :"mutation.enable_operators"),
        disable_operators: parse_symbol_list(opts[:disable_operators], key: :"mutation.disable_operators"),
        skip_sites: parse_symbol_list(opts[:skip_sites], key: :"mutation.skip_sites"),
        skip_uncovered: parse_boolean(opts[:skip_uncovered], key: :"mutation.skip_uncovered"),
        probe_first: parse_boolean(opts[:probe_first], key: :"mutation.probe_first")
      )
    end

    def build_specs_section(raw)
      opts = extract_section_hash(:specs, raw)
      Specs.new(
        preload: parse_preload(opts[:preload]),
        mappings: normalize_mappings(opts[:mappings]),
        pattern: parse_optional_string(opts[:pattern], key: :"specs.pattern"),
        fallback_full_suite: parse_boolean(opts[:fallback_full_suite], key: :"specs.fallback_full_suite")
      )
    end

    def build_reporting_section(raw, output_override:)
      opts = extract_section_hash(:reporting, raw)
      Reporting.new(
        formats: parse_formats(opts[:format], output_override: output_override),
        suggest_tests: parse_boolean(opts[:suggest_tests], key: :"reporting.suggest_tests"),
        include_killed: parse_boolean(opts[:include_killed], key: :"reporting.include_killed"),
        progress: parse_boolean(opts[:progress], key: :"reporting.progress"),
        color: parse_color(opts[:color])
      )
    end

    def build_timeout_section(raw)
      opts = extract_section_hash(:timeout, raw)
      Timeout.new(
        seconds: opts[:seconds].nil? ? nil : parse_float(opts[:seconds], key: :"timeout.seconds"),
        factor: parse_float(opts[:factor], key: :"timeout.factor"),
        baseline_seconds: opts[:baseline_seconds].nil? ? nil : parse_float(opts[:baseline_seconds], key: :"timeout.baseline_seconds")
      )
    end

    def build_database_section(raw)
      opts = extract_section_hash(:database, raw)
      pg_db = opts[:pg_maintenance_db]
      raise ConfigurationError, "Invalid database.pg_maintenance_db '#{pg_db.inspect}': expected a non-empty String" unless pg_db.is_a?(String) && !pg_db.empty?

      Database.new(
        copy_workers: parse_boolean(opts[:copy_workers], key: :"database.copy_workers"),
        pg_maintenance_db: pg_db.freeze,
        sqlite_tmp_dir: parse_optional_string(opts[:sqlite_tmp_dir], key: :"database.sqlite_tmp_dir")
      )
    end

    def build_cache_section(raw)
      opts = extract_section_hash(:cache, raw)
      raise ConfigurationError, "Invalid cache.dir '#{opts[:dir].inspect}': expected a non-empty String" unless opts[:dir].is_a?(String) && !opts[:dir].empty?

      Cache.new(
        enabled: parse_boolean(opts[:enabled], key: :"cache.enabled"),
        dir: opts[:dir].to_s.freeze
      )
    end

    def validate_values!
      validate_enums!
      validate_numeric_ranges!
      validate_operators!
    end

    def validate_enums!
      output_targets.each do |dest|
        next if Reporter::Registry.registered?(dest.format)

        raise ConfigurationError, "Invalid format '#{dest.format}'. Expected one of: #{Reporter::Registry.formats.join(", ")}"
      end
      unless Integration::Registry.registered?(@integration)
        raise ConfigurationError, "Invalid integration '#{@integration}'. Expected one of: #{Integration::Registry.names.join(", ")}"
      end
      raise ConfigurationError, "Invalid profile '#{@mutation.profile}'. Expected one of: #{VALID_PROFILES.join(", ")}" unless VALID_PROFILES.include?(@mutation.profile)

      invalid_sites = @mutation.skip_sites - VALID_SKIP_SITES
      return if invalid_sites.empty?

      raise ConfigurationError, "Invalid skip_sites #{invalid_sites.join(", ")}. Expected subset of: #{VALID_SKIP_SITES.join(", ")}"
    end

    def validate_numeric_ranges!
      if @min_score < 0.0 || @min_score > 1.0
        hint = @min_score > 1.0 ? " (use a decimal like #{(@min_score / 100.0).round(2)} for #{@min_score.round(1)}%)" : ""
        raise ConfigurationError, "Invalid min_score '#{@min_score}': must be between 0.0 and 1.0#{hint}"
      end

      raise ConfigurationError, "Invalid jobs '#{@jobs}': must be >= 1" if !@jobs.nil? && @jobs < 1
      raise ConfigurationError, "Invalid fail_fast '#{@fail_fast}': must be >= 1" if !@fail_fast.nil? && @fail_fast < 1
      raise ConfigurationError, "Invalid timeout.seconds '#{@timeout.seconds}': must be > 0" if !@timeout.seconds.nil? && @timeout.seconds <= 0.0
      if !@timeout.baseline_seconds.nil? && @timeout.baseline_seconds <= 0.0
        raise ConfigurationError, "Invalid timeout.baseline_seconds '#{@timeout.baseline_seconds}': must be > 0"
      end
      return unless @timeout.factor <= 0.0

      raise ConfigurationError, "Invalid timeout.factor '#{@timeout.factor}': must be > 0"
    end

    def validate_operators!
      known = Mutator::Operators.names
      invalid = (@mutation.enable_operators + @mutation.disable_operators).uniq - known
      return if invalid.empty?

      raise ConfigurationError, "Unknown mutation operator(s): #{invalid.join(", ")}. Known operators: #{known.join(", ")}"
    end
  end
end
