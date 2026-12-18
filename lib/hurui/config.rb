# frozen_string_literal: true

require "etc"
require "yaml"

module Hurui
  class Config
    CONFIG_FILES = %w[.hurui.yml config/hurui.yml].freeze
    VALID_FORMATS = %i[text json html github].freeze
    VALID_PROFILES = %i[default light].freeze
    VALID_SKIP_SITES = %w[logging debug_output error_messages requires].freeze

    DEFAULTS = {
      target_files: [],
      exclude: [],
      spec_files: [],
      spec_mappings: {},
      spec_pattern: nil,
      since: nil,
      target: nil,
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
      suggest_tests: false,
      progress: true,
      line_ranges: {},
      verbose: false,
      quiet: false
    }.freeze

    attr_reader :target_files, :exclude, :spec_files, :spec_mappings, :spec_pattern,
                :since, :target, :preload, :jobs, :timeout,
                :timeout_factor, :timeout_floor, :timeout_ceiling,
                :format, :output, :min_score, :fail_fast, :profile,
                :skip_uncovered, :skip_heredoc_literals, :skip_sites,
                :probe_first, :incremental, :cache_dir, :baseline,
                :stop_on_kill, :fallback_to_full_suite, :copy_worker_databases,
                :suggest_tests, :progress, :line_ranges, :verbose, :quiet, :config_file

    def initialize(**options)
      skip_config = options.delete(:skip_config_file)
      @config_file = options.delete(:config_file)
      file_opts = skip_config ? {} : load_config_file(@config_file)
      merged = DEFAULTS.merge(file_opts)
      options.each { |key, value| merged[key] = value unless value.nil? }

      raw_targets, parsed_ranges = parse_target_files_and_ranges(merged[:target_files])
      @target_files = raw_targets
      @exclude = Array(merged[:exclude]).map { |pattern| normalize_path(pattern.to_s) }.reject(&:empty?).uniq
      @line_ranges = merge_line_ranges(merged[:line_ranges] || {}, parsed_ranges)

      @spec_files = Array(merged[:spec_files]).map { |path| normalize_path(path.to_s) }.uniq
      @spec_mappings = normalize_mappings(merged[:spec_mappings])
      @spec_pattern = merged[:spec_pattern]
      @since = merged[:since]
      @target = merged[:target]
      @preload = merged[:preload]
      @jobs = resolve_jobs(merged[:jobs])
      @timeout = merged[:timeout]&.to_f
      @timeout_factor = merged[:timeout_factor].to_f
      @timeout_floor = merged[:timeout_floor].to_f
      @timeout_ceiling = merged[:timeout_ceiling].to_f

      @format = merged[:format].to_sym
      raise Hurui::Error, "Invalid format '#{@format}'. Expected one of: #{VALID_FORMATS.join(", ")}" unless VALID_FORMATS.include?(@format)

      @output = merged[:output]
      @min_score = merged[:min_score].to_f
      @fail_fast = merged[:fail_fast]&.to_i

      @profile = merged[:profile].to_sym
      raise Hurui::Error, "Invalid profile '#{@profile}'. Expected one of: #{VALID_PROFILES.join(", ")}" unless VALID_PROFILES.include?(@profile)

      @skip_uncovered = merged[:skip_uncovered] ? true : false
      @skip_heredoc_literals = merged[:skip_heredoc_literals] ? true : false
      @skip_sites = Array(merged[:skip_sites]).map(&:to_s).uniq
      @probe_first = merged[:probe_first] ? true : false
      @incremental = merged[:incremental] ? true : false
      @cache_dir = merged[:cache_dir].to_s
      @baseline = merged[:baseline] ? true : false
      @stop_on_kill = merged[:stop_on_kill] ? true : false
      @fallback_to_full_suite = merged[:fallback_to_full_suite] ? true : false
      @copy_worker_databases = merged[:copy_worker_databases] ? true : false
      @suggest_tests = merged[:suggest_tests] ? true : false
      @progress = merged[:progress] ? true : false
      @verbose = merged[:verbose] ? true : false
      @quiet = merged[:quiet] ? true : false

      apply_since! if @since
      apply_exclusions! unless @exclude.empty?
      freeze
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
    def verbose? = @verbose
    def quiet? = @quiet
    def json? = @format == :json
    def html? = @format == :html
    def github? = @format == :github
    def text? = @format == :text

    def excluded_path?(path)
      return false if @exclude.empty?

      normalized = normalize_path(path.to_s)
      @exclude.any? do |pattern|
        File.fnmatch?(pattern, normalized, File::FNM_PATHNAME | File::FNM_EXTGLOB) ||
          normalized.start_with?("#{pattern.chomp("/")}/")
      end
    end

    def effective_preload
      return nil if @preload == false
      return @preload if @preload

      %w[spec/rails_helper.rb spec/spec_helper.rb].find { |path| File.exist?(path) }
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
      return true if @target.nil? || @target.empty?

      expr = @target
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

    def load_config_file(explicit_path = nil)
      path = if explicit_path
               raise Hurui::Error, "Config file not found: #{explicit_path}" unless File.exist?(explicit_path)

               explicit_path
             else
               CONFIG_FILES.find { |file| File.exist?(file) }
             end
      return {} unless path

      raw = YAML.safe_load_file(path, permitted_classes: [Symbol]) || {}
      raw.transform_keys(&:to_sym)
    rescue Psych::SyntaxError => error
      raise Hurui::Error, "Invalid YAML in #{path}: #{error.message}"
    end

    def parse_target_files_and_ranges(entries)
      files = []
      ranges = {}
      Array(entries).each do |entry|
        str = entry.to_s
        if (match = str.match(/\A(.+\.rb):(\d+)(?:-(\d*))?\z/))
          path = normalize_path(match[1])
          start_line = match[2].to_i
          end_line = if match[3].nil?
                       start_line
                     elsif match[3].empty?
                       Float::INFINITY
                     else
                       match[3].to_i
                     end
          files << path
          (ranges[path] ||= []) << (start_line..end_line)
        else
          path = normalize_path(str)
          if File.directory?(path)
            Dir.glob(File.join(path, "**", "*.rb")).each { |file| files << normalize_path(file) }
          else
            files << path
          end
        end
      end
      [files.uniq, ranges]
    end

    def merge_line_ranges(base, extra)
      merged = base.transform_keys { |key| normalize_path(key.to_s) }
      extra.each do |key, value|
        merged[key] = (merged[key] || []) + value
      end
      merged
    end

    def normalize_mappings(raw)
      return {} unless raw.is_a?(Hash)

      raw.each_with_object({}) do |(key, value), acc|
        acc[normalize_path(key.to_s)] = Array(value).map { |path| normalize_path(path.to_s) }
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

    def apply_since!
      only = @target_files.empty? ? nil : @target_files
      diff = GitDiff.changed_lines(@since, only_files: only)
      @target_files = diff.keys.sort
      @line_ranges = merge_line_ranges(@line_ranges, diff)
    end

    def apply_exclusions!
      @target_files = @target_files.reject { |path| excluded_path?(path) }
      @line_ranges = @line_ranges.reject { |path, _| excluded_path?(path) }
    end
  end
end
