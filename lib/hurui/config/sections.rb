# frozen_string_literal: true

module Hurui
  class Config
    # Destination format and optional output file path.
    # @api public
    OutputTarget = Data.define(:format, :output) do
      def to_spec_entry
        output ? "#{format}:#{output}" : format
      end
    end

    # Mutation generation & operator filtering settings (`mutation:` in `.hurui.yml`).
    # @api public
    Mutation = Data.define(:profile, :enable_operators, :disable_operators, :skip_sites, :skip_uncovered, :probe_first) do
      def light? = profile == :light
      def strict? = !light?
      def skip_uncovered? = skip_uncovered
      def probe_first? = probe_first
      def skip_site?(name) = skip_sites.include?(name.to_sym)
      def to_config_hash = to_h
    end

    # Spec discovery and preload settings (`specs:` in `.hurui.yml`).
    # @api public
    Specs = Data.define(:preload, :mappings, :pattern, :fallback_full_suite) do
      def fallback_full_suite? = fallback_full_suite
      def to_config_hash = to_h
    end

    # Output format and presentation settings (`reporting:` in `.hurui.yml`).
    # @api public
    Reporting = Data.define(:formats, :suggest_tests, :include_killed, :progress, :color) do
      def format = formats.first.format
      def output_targets = formats
      def suggest_tests? = suggest_tests
      def include_killed? = include_killed
      def progress? = progress
      def json? = format == :json
      def html? = format == :html
      def github? = format == :github
      def text? = format == :text

      def color?(io: $stdout)
        return false if color == false
        return true if color == true
        return false if ENV.key?("NO_COLOR") && !ENV["NO_COLOR"].empty?

        io.respond_to?(:tty?) && io.tty?
      end

      def to_config_hash
        {
          format: formats.length == 1 ? formats.first.to_spec_entry : formats.map(&:to_spec_entry),
          suggest_tests: suggest_tests,
          include_killed: include_killed,
          progress: progress,
          color: color
        }
      end
    end

    # Per-mutation and baseline timeout settings (`timeout:` in `.hurui.yml`).
    # @api public
    Timeout = Data.define(:seconds, :factor, :baseline_seconds) do
      def initialize(seconds:, factor:, baseline_seconds: nil)
        super
      end

      def effective_seconds(baseline_sec = nil, worker_count: 1)
        return seconds if seconds&.positive?

        contention = worker_count > 1 ? (1.0 + ((worker_count - 1) * 0.25)) : 1.0
        floor = [Timeout::DEFAULT_FLOOR * [contention, 2.0].min, Timeout::DEFAULT_CEILING].min
        return floor unless baseline_sec&.positive?

        (baseline_sec * factor * contention).clamp(floor, Timeout::DEFAULT_CEILING)
      end

      def effective_baseline_seconds
        return baseline_seconds if baseline_seconds&.positive?

        [Timeout::DEFAULT_BASELINE_SECONDS, seconds ? seconds * 10.0 : 0.0].max
      end

      def to_config_hash = to_h
    end

    Timeout.const_set(:DEFAULT_FLOOR, 10.0)
    Timeout.const_set(:DEFAULT_CEILING, 60.0)
    Timeout.const_set(:DEFAULT_BASELINE_SECONDS, 300.0)

    # ActiveRecord worker database isolation settings (`database:` in `.hurui.yml`).
    # @api public
    Database = Data.define(:copy_workers, :pg_maintenance_db, :sqlite_tmp_dir) do
      def copy_workers? = copy_workers
      def to_config_hash = to_h
    end

    # Incremental verdict cache settings (`cache:` in `.hurui.yml`).
    # @api public
    Cache = Data.define(:enabled, :dir) do
      def enabled? = enabled
      def to_config_hash = to_h
    end
  end
end
