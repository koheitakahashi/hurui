# frozen_string_literal: true

module Hurui
  module Reporter
    # Human-friendly terminal reporter for `hurui run`.
    class Text
      def initialize(config:)
        @config = config
      end

      def render(report)
        lines = []

        if report.baseline_failed
          lines << "Hurui v#{Hurui::VERSION} — BASELINE FAILED"
          lines << ""
          lines << "  #{report.baseline_error}"
          lines << ""
          lines << "Fix failing specs before running mutation testing (or pass --no-baseline)."
          return "#{lines.join("\n")}\n"
        end

        pct = format("%.2f%%", report.score * 100.0)
        status_label = report.passed?(min_score: @config.min_score) ? "PASS" : "FAIL"

        lines << "Hurui v#{Hurui::VERSION} — #{status_label} (score: #{pct})"
        lines << ("-" * 64)
        lines << format(
          "Total: %d | Killed: %d | Survived: %d | Uncovered: %d | Timeout: %d | Error: %d",
          report.total, report.killed, report.survived, report.uncovered, report.timeouts, report.errors
        )
        mps = report.mutations_per_second
        mps_str = mps >= 10.0 ? format("%.0f", mps) : format("%.2f", mps)
        lines << format(
          "Duration: %.3fs (plan: %.3fs, base: %.3fs, exec: %.3fs) | %s mut/s",
          report.duration,
          report.phases[:planning].to_f,
          report.phases[:baseline].to_f,
          report.phases[:execution].to_f,
          mps_str
        )
        lines << "Cached: #{report.cached_count} mutations (incremental)" if report.cached_count > 0
        lines << "Unresolved: #{report.unresolved} mutations (no matching spec)" if report.unresolved > 0

        notable = report.survived_results + report.uncovered_results + report.timeout_results + report.error_results
        if notable.any?
          lines << ""
          lines << "Findings (#{notable.length}):"
          notable.each do |res|
            m = res.mutation
            idx = report.source_indices[m.file_path]
            tag = res.status.to_s.upcase
            extra = res.implied_by ? " (implied by ##{res.implied_by})" : ""
            lines << ""
            lines << "  [#{tag}] #{m.subject_name} (#{m.operator}) at #{m.location}#{extra}"
            if idx
              m.diff(idx).each_line(chomp: true) { |dl| lines << "    #{dl}" }
            end
            lines << "    Error: #{res.error_message}" if res.error_message && (res.error? || res.timeout?)
            if @config.suggest_tests? && (res.survived? || res.uncovered?)
              lines << "    Suggestion:"
              Suggestion.for(m).each_line(chomp: true) { |sl| lines << "      #{sl}" }
            end
          end
        end

        if @config.min_score > 0 && !report.passed?(min_score: @config.min_score)
          lines << ""
          lines << format("Minimum score %.2f%% not met (actual: %.2f%%).", @config.min_score * 100.0, report.score * 100.0)
        end

        "#{lines.join("\n")}\n"
      end
    end
  end
end
