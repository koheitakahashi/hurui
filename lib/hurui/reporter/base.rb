# frozen_string_literal: true

module Hurui
  module Reporter
    # Base class for built-in and custom Hurui reporters.
    #
    # @api public
    class Base
      ANSI_CODES = {
        red: "\e[31m",
        green: "\e[32m",
        yellow: "\e[33m",
        cyan: "\e[36m",
        magenta: "\e[35m",
        dim: "\e[2m",
        bold: "\e[1m",
        reset: "\e[0m"
      }.freeze

      attr_reader :config

      def initialize(config:)
        @config = config
      end

      # Renders `report` into a String. Pass `color: true` to enable ANSI coloring where supported.
      #
      # @api public
      def render(_report, color: false)
        raise NotImplementedError, "#{self.class}#render must be implemented"
      end

      # Returns true for machine-readable / structured output formats (e.g. JSON, HTML, GitHub)
      # whose stdout stream should be kept clean from noisy app logs.
      def structured?
        false
      end

      # Returns true if `--quiet` should suppress stdout output when no output file is set.
      def quiet_suppressible?
        !structured?
      end

      protected

      def notable_results(report)
        report.survived_results + report.uncovered_results + report.timeout_results + report.error_results + report.unresolved_results
      end

      def formatted_score(report)
        format("%.2f%%", report.score * 100.0)
      end

      def diff_for(mutation, report)
        report.diff_for(mutation)
      end

      def suggestion_for(result)
        return nil unless @config.reporting.suggest_tests? && (result.survived? || result.uncovered?)

        Mutator::Suggestion.for(result.mutation)
      end

      def colorize(text, *styles, enabled:)
        return text unless enabled && !styles.empty?

        prefix = styles.filter_map { |style| ANSI_CODES[style] }.join
        "#{prefix}#{text}#{ANSI_CODES[:reset]}"
      end
    end
  end
end
