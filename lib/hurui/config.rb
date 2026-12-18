# frozen_string_literal: true

require "etc"

module Hurui
  # Immutable configuration object for a Hurui mutation testing run.
  #
  # @api public
  class Config
    CONFIG_FILES = ConfigLoader::DEFAULT_FILES
    VALID_FORMATS = Reporter::Registry::BUILTINS.keys.freeze
    VALID_PROFILES = %i[default light].freeze
    VALID_SKIP_SITES = %w[logging debug_output error_messages requires].freeze
    ADDITIVE_ARRAY_KEYS = %i[exclude skip_sites].freeze

    DEFAULTS = {
      root: nil,
      target_files: [],
      exclude: [],
      git_exclude: nil,
      spec_files: [],
      spec_mappings: {},
      spec_pattern: nil,
      since: nil,
      target: [],
      preload: nil,
      jobs: nil,
      timeout: nil,
      timeout_factor: 10.0,
      timeout_floor: 10.0,
      timeout_ceiling: 60.0,
      format: :text,
      output: nil,
      min_score: 0.0,
      fail_fast: nil,
      profile: :default,
      enable_operators: [],
      disable_operators: [],
      skip_uncovered: true,
      skip_heredoc_literals: false,
      skip_sites: [],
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
      line_ranges: {},
      include_killed: false,
      verbose: false,
      debug: false,
      quiet: false
    }.freeze

    KNOWN_KEYS = (DEFAULTS.keys + ConfigLoader::KEY_ALIASES.keys + %i[config_file skip_config_file]).freeze

    attr_reader :root, :target_files, :exclude, :git_exclude, :spec_files, :spec_mappings,
                :spec_pattern, :since, :targets, :preload, :jobs, :timeout,
                :timeout_factor, :timeout_floor, :timeout_ceiling,
                :format, :output, :min_score, :fail_fast, :profile,
                :enable_operators, :disable_operators,
                :skip_uncovered, :skip_heredoc_literals, :skip_sites,
                :probe_first, :incremental, :cache_dir, :baseline,
                :stop_on_kill, :fallback_to_full_suite, :copy_worker_databases,
                :pg_maintenance_db, :sqlite_tmp_dir,
                :suggest_tests, :progress, :color, :line_ranges,
                :include_killed, :verbose, :debug, :quiet, :config_file

    # Loads config from `.hurui.yml` / `config_file` merged with explicit overrides.
    def self.load(**)
      new(**)
    end

    def initialize(**options)
      validate_option_keys!(options)
      skip_config = options.delete(:skip_config_file)
      @config_file = options.delete(:config_file)
      @root = options[:root] ? File.expand_path(options[:root]) : nil

      file_opts = skip_config ? {} : ConfigLoader.load(@config_file, root: @root)
      validate_option_keys!(file_opts, source: @config_file || "config file")
      @root ||= File.expand_path(file_opts[:root]) if file_opts[:root]

      merged = merge_options(file_opts, options)
      assign_attributes!(merged)
      validate_values!
      resolve_targets!(merged)
      freeze
    end

    # Backward-compatible single-target reader (returns first target or nil).
    def target
      @targets.first
    end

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
    def progress? = @progress && !@quiet && @format == :text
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
      return path if @root.nil? || path.nil? || File.absolute_path?(path)

      File.join(@root, path)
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

    private

    def validate_option_keys!(opts, source: "options")
      unknown = opts.keys.map(&:to_sym) - KNOWN_KEYS
      return if unknown.empty?

      raise ConfigurationError,
            "Unknown configuration key(s) in #{source}: #{unknown.join(", ")}"
    end

    def merge_options(file_opts, cli_opts)
      merged = DEFAULTS.dup
      file_opts.each do |raw_key, val|
        next if val.nil?

        key = ConfigLoader::KEY_ALIASES.fetch(raw_key.to_sym, raw_key.to_sym)
        merged[key] = val
      end
      cli_opts.each do |raw_key, val|
        next if val.nil?

        key = ConfigLoader::KEY_ALIASES.fetch(raw_key.to_sym, raw_key.to_sym)
        merged[key] = if ADDITIVE_ARRAY_KEYS.include?(key) && !Array(merged[key]).empty?
                        (Array(merged[key]) + Array(val)).uniq
                      else
                        val
                      end
      end
      merged
    end

    def assign_attributes!(merged)
      assign_target_attrs!(merged)
      assign_execution_attrs!(merged)
      assign_feature_flags!(merged)
    end

    def assign_target_attrs!(merged)
      @exclude = Array(merged[:exclude]).map { |path| normalize_path(path.to_s) }.reject(&:empty?).uniq
      @git_exclude = merged[:git_exclude]&.map(&:to_s)
      @spec_files = Array(merged[:spec_files]).map { |path| normalize_path(path.to_s) }.uniq
      @spec_mappings = normalize_mappings(merged[:spec_mappings])
      @spec_pattern = merged[:spec_pattern]
      @since = merged[:since]
      @targets = Array(merged[:target]).map(&:to_s).reject(&:empty?).uniq
      @enable_operators = Array(merged[:enable_operators]).map(&:to_sym).uniq
      @disable_operators = Array(merged[:disable_operators]).map(&:to_sym).uniq
      @skip_sites = Array(merged[:skip_sites]).map(&:to_s).reject(&:empty?).uniq
    end

    def assign_execution_attrs!(merged)
      @preload = merged[:preload]
      @raw_jobs = merged[:jobs]
      @jobs = resolve_jobs(@raw_jobs)
      @timeout = merged[:timeout]&.to_f
      @timeout_factor = merged[:timeout_factor].to_f
      @timeout_floor = merged[:timeout_floor].to_f
      @timeout_ceiling = merged[:timeout_ceiling].to_f
      @format = merged[:format].to_sym
      @output = merged[:output]
      @min_score = merged[:min_score].to_f
      @fail_fast = merged[:fail_fast]&.to_i
      @profile = merged[:profile].to_sym
      @cache_dir = merged[:cache_dir].to_s
      @pg_maintenance_db = merged[:pg_maintenance_db].to_s
      @sqlite_tmp_dir = merged[:sqlite_tmp_dir]&.to_s
      @color = merged[:color]
    end

    def assign_feature_flags!(merged)
      @skip_uncovered = !merged[:skip_uncovered].nil? && merged[:skip_uncovered] != false
      @skip_heredoc_literals = merged[:skip_heredoc_literals] ? true : false
      @probe_first = merged[:probe_first] ? true : false
      @incremental = merged[:incremental] ? true : false
      @baseline = merged[:baseline] ? true : false
      @stop_on_kill = merged[:stop_on_kill] ? true : false
      @fallback_to_full_suite = merged[:fallback_to_full_suite] ? true : false
      @copy_worker_databases = merged[:copy_worker_databases] ? true : false
      @suggest_tests = merged[:suggest_tests] ? true : false
      @progress = merged[:progress] ? true : false
      @include_killed = merged[:include_killed] ? true : false
      @verbose = @include_killed
      @debug = merged[:debug] ? true : false
      @quiet = merged[:quiet] ? true : false
    end

    def validate_values!
      validate_enums!
      validate_numeric_ranges!
      validate_operators!
    end

    def validate_enums!
      unless Reporter::Registry.registered?(@format)
        raise ConfigurationError,
              "Invalid format '#{@format}'. Expected one of: #{Reporter::Registry.formats.join(", ")}"
      end

      unless VALID_PROFILES.include?(@profile)
        raise ConfigurationError,
              "Invalid profile '#{@profile}'. Expected one of: #{VALID_PROFILES.join(", ")}"
      end

      invalid_sites = @skip_sites - VALID_SKIP_SITES
      return if invalid_sites.empty?

      raise ConfigurationError,
            "Invalid skip_sites #{invalid_sites.join(", ")}. Expected subset of: #{VALID_SKIP_SITES.join(", ")}"
    end

    def validate_numeric_ranges!
      if @min_score < 0.0 || @min_score > 1.0
        hint = @min_score > 1.0 ? " (use a decimal like #{(@min_score / 100.0).round(2)} for #{@min_score.round(1)}%)" : ""
        raise ConfigurationError, "Invalid min_score '#{@min_score}': must be between 0.0 and 1.0#{hint}"
      end

      raise ConfigurationError, "Invalid jobs '#{@raw_jobs}': must be >= 1" if !@raw_jobs.nil? && @raw_jobs.to_i < 1
      raise ConfigurationError, "Invalid fail_fast '#{@fail_fast}': must be >= 1" if !@fail_fast.nil? && @fail_fast < 1
      raise ConfigurationError, "Invalid timeout '#{@timeout}': must be > 0" if !@timeout.nil? && @timeout <= 0.0
      raise ConfigurationError, "Timeout parameters (factor, floor, ceiling) must be > 0" if @timeout_factor <= 0.0 || @timeout_floor <= 0.0 || @timeout_ceiling <= 0.0

      return unless @timeout_floor > @timeout_ceiling

      raise ConfigurationError,
            "Invalid timeout bounds: timeout_floor (#{@timeout_floor}) cannot exceed timeout_ceiling (#{@timeout_ceiling})"
    end

    def validate_operators!
      known = Mutator::Operators.names
      invalid = (@enable_operators + @disable_operators).uniq - known
      return if invalid.empty?

      raise ConfigurationError,
            "Unknown mutation operator(s): #{invalid.join(", ")}. Known operators: #{known.join(", ")}"
    end

    def resolve_targets!(merged)
      resolved = TargetResolver.resolve(
        entries: merged[:target_files],
        line_ranges: merged[:line_ranges],
        since: @since,
        exclude: @exclude,
        git_exclude: @git_exclude,
        root: @root
      )
      @target_files = resolved.target_files
      @line_ranges = resolved.line_ranges
    end

    def match_single_target?(subject, expr)
      if expr.start_with?("source:")
        glob = expr.delete_prefix("source:")
        File.fnmatch?(glob, subject.file_path, File::FNM_PATHNAME | File::FNM_EXTGLOB)
      elsif expr.end_with?("*")
        prefix = expr.delete_suffix("*")
        subject.name.start_with?(prefix) || subject.namespace.start_with?(prefix)
      elsif expr.end_with?("#")
        !subject.singleton? && subject.namespace == expr.delete_suffix("#")
      elsif expr.end_with?(".")
        subject.singleton? && subject.namespace == expr.delete_suffix(".")
      elsif expr.include?("#") || expr.include?(".")
        subject.name == expr
      else
        subject.namespace == expr || subject.name.start_with?("#{expr}#", "#{expr}.")
      end
    end

    def normalize_mappings(raw)
      return {} unless raw.is_a?(Hash)

      raw.each_with_object({}) do |(key, val), acc|
        acc[normalize_path(key.to_s)] = Array(val).map { |path| normalize_path(path.to_s) }
      end
    end

    def normalize_path(path)
      path.delete_prefix("./")
    end

    def resolve_jobs(value)
      return [value.to_i, 1].max if value

      if RUBY_PLATFORM.include?("darwin")
        p_cores = self.class.darwin_perf_cores
        return [p_cores, 1].max if p_cores&.positive?
      end

      [Etc.nprocessors, 1].max
    end
  end
end
