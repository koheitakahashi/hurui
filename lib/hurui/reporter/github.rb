# frozen_string_literal: true

module Hurui
  module Reporter
    # GitHub Actions workflow command reporter (`--format github`).
    # Emits inline PR annotations (`::warning` / `::error`) on surviving, uncovered,
    # timed-out, and errored mutations, plus a summary annotation.
    class Github
      def initialize(config:)
        @config = config
      end

      def render(report)
        lines = []

        if report.baseline_failed
          msg = escape_data(report.baseline_error.to_s)
          lines << "::error title=Hurui Baseline Failed::#{msg}"
          return "#{lines.join("\n")}\n"
        end

        notable = report.survived_results + report.uncovered_results + report.timeout_results + report.error_results
        notable.each do |res|
          lines << format_annotation(res, report)
        end

        pct = format("%.2f%%", report.score * 100.0)
        summary = "Score: #{pct} | Total: #{report.total} | Killed: #{report.killed} | " \
                  "Survived: #{report.survived} | Uncovered: #{report.uncovered} | " \
                  "Timeout: #{report.timeouts} | Error: #{report.errors}"

        if report.passed?(min_score: @config.min_score)
          lines << "::notice title=Hurui Mutation Report::#{escape_data(summary)}"
        elsif report.fail_fast_triggered?
          lines << "::error title=Hurui Fail-Fast Triggered::#{escape_data("#{summary} (fail_fast: #{@config.fail_fast})")}"
        elsif report.errors.positive?
          lines << "::error title=Hurui Execution Errors::#{escape_data(summary)}"
        elsif report.total.positive? && report.denominator.zero? && report.unresolved.positive?
          lines << "::error title=Hurui Unresolved Specs::#{escape_data(summary)}"
        else
          min_pct = format("%.2f%%", @config.min_score * 100.0)
          lines << "::error title=Hurui Minimum Score Not Met::#{escape_data("#{summary} (min_score: #{min_pct})")}"
        end

        "#{lines.join("\n")}\n"
      end

      private

      def format_annotation(res, report)
        mutation = res.mutation
        idx = report.source_indices[mutation.file_path]
        level = res.error? || res.timeout? ? "error" : "warning"
        tag = res.status.to_s.upcase
        title = "[#{tag}] #{mutation.subject_name} (#{mutation.operator})"

        parts = []
        parts << mutation.diff(idx) if idx
        parts << "Error: #{res.error_message}" if res.error_message && (res.error? || res.timeout?)
        parts << "Suggestion:\n#{Suggestion.for(mutation)}" if @config.suggest_tests? && (res.survived? || res.uncovered?)
        body = parts.empty? ? title : parts.join("\n")

        props = [
          "file=#{escape_property(mutation.file_path)}",
          "line=#{mutation.line}",
          "endLine=#{mutation.end_line}",
          "title=#{escape_property(title)}"
        ].join(",")

        "::#{level} #{props}::#{escape_data(body)}"
      end

      def escape_data(str)
        str.to_s.gsub("%", "%25").gsub("\r", "%0D").gsub("\n", "%0A")
      end

      def escape_property(str)
        escape_data(str).gsub(":", "%3A").gsub(",", "%2C")
      end
    end
  end
end
