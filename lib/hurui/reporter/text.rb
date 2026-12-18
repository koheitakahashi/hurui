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
        lines << "Total: #{report.total} | Killed: #{report.killed} | Survived: #{report.survived} | " \
                 "Uncovered: #{report.uncovered} | Timeout: #{report.timeouts} | Error: #{report.errors}"
        mps = report.mutations_per_second
        mps_str = mps >= 10.0 ? format("%.0f", mps) : format("%.2f", mps)
        lines << format(
          "Duration: %<dur>.3fs (plan: %<plan>.3fs, base: %<base>.3fs, exec: %<exec>.3fs) | %<mps>s mut/s",
          dur: report.duration,
          plan: report.phases[:planning].to_f,
          base: report.phases[:baseline].to_f,
          exec: report.phases[:execution].to_f,
          mps: mps_str
        )
        lines << "Cached: #{report.cached_count} mutations (incremental)" if report.cached_count.positive?
        lines << "Disabled: #{report.disabled_count} method(s) (# hurui:disable)" if report.disabled_count.positive?
        lines << "Unresolved: #{report.unresolved} mutations (no matching spec)" if report.unresolved.positive?
        lines << "Stopped early: --fail-fast threshold (#{@config.fail_fast}) reached." if report.fail_fast_triggered?

        notable = report.survived_results + report.uncovered_results + report.timeout_results + report.error_results
        if notable.any?
          lines << ""
          lines << "Findings (#{notable.length}):"
          notable.each do |res|
            mutation = res.mutation
            idx = report.source_indices[mutation.file_path]
            tag = res.status.to_s.upcase
            extra = res.implied_by ? " (implied by ##{res.implied_by})" : ""
            lines << ""
            lines << "  [#{tag}] #{mutation.subject_name} (#{mutation.operator}) at #{mutation.location}#{extra}"
            mutation.diff(idx).each_line(chomp: true) { |dl| lines << "    #{dl}" } if idx
            lines << "    Error: #{res.error_message}" if res.error_message && (res.error? || res.timeout?)
            if @config.suggest_tests? && (res.survived? || res.uncovered?)
              lines << "    Suggestion:"
              Suggestion.for(mutation).each_line(chomp: true) { |sl| lines << "      #{sl}" }
            end
          end
        end

        if @config.min_score.positive? && !report.passed?(min_score: @config.min_score)
          lines << ""
          lines << format(
            "Minimum score %<min>.2f%% not met (actual: %<actual>.2f%%).",
            min: @config.min_score * 100.0,
            actual: report.score * 100.0
          )
        end

        "#{lines.join("\n")}\n"
      end
    end
  end
end
