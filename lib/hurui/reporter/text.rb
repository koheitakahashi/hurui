# frozen_string_literal: true

module Hurui
  module Reporter
    # Human-friendly terminal reporter for `hurui run` with optional ANSI coloring.
    #
    # @api public
    class Text < Base
      def render(report, color: false)
        use_color = color ? true : false
        return render_baseline_failure(report, use_color) if report.baseline_failed?

        lines = build_header_lines(report, use_color)
        append_findings(lines, report, use_color)
        append_killed(lines, report, use_color) if @config.reporting.include_killed?
        append_failure_footer(lines, report, use_color)
        "#{lines.join("\n")}\n"
      end

      private

      def render_baseline_failure(report, use_color)
        title = colorize("Hurui v#{Hurui::VERSION} — BASELINE FAILED", :bold, :red, enabled: use_color)
        lines = [
          title,
          "",
          "  #{report.baseline_error}",
          "",
          "Fix failing specs before running mutation testing (or pass --no-baseline)."
        ]
        "#{lines.join("\n")}\n"
      end

      def build_header_lines(report, use_color)
        pct = formatted_score(report)
        passed = report.passed?
        status_label = colorize(passed ? "PASS" : "FAIL", :bold, passed ? :green : :red, enabled: use_color)
        mps = report.mutations_per_second
        mps_str = mps >= 10.0 ? format("%.0f", mps) : format("%.2f", mps)

        lines = [
          "Hurui v#{Hurui::VERSION} — #{status_label} (score: #{pct})",
          "-" * 64,
          "Total: #{report.total} | Killed: #{report.killed} | Survived: #{report.survived} | " \
          "Uncovered: #{report.uncovered} | Timeout: #{report.timeouts} | Error: #{report.errors}",
          format(
            "Duration: %<dur>.3fs (plan: %<plan>.3fs, base: %<base>.3fs, exec: %<exec>.3fs) | %<mps>s mut/s",
            dur: report.duration,
            plan: report.phases[:planning].to_f,
            base: report.phases[:baseline].to_f,
            exec: report.phases[:execution].to_f,
            mps: mps_str
          )
        ]
        lines << "Cached: #{report.cached_count} mutations (incremental)" if report.cached_count.positive?
        lines << "Disabled: #{report.disabled_count} method(s) (# hurui:disable)" if report.disabled_count.positive?
        lines << "Unresolved: #{report.unresolved} mutations (no matching spec)" if report.unresolved.positive?
        if report.fail_fast_triggered?
          limit = report.fail_fast_limit || @config.fail_fast
          suffix = limit ? " (#{limit})" : ""
          lines << colorize("Stopped early: --fail-fast threshold#{suffix} reached.", :yellow, enabled: use_color)
        end
        lines
      end

      def append_findings(lines, report, use_color)
        notable = notable_results(report)
        return if notable.empty?

        lines << ""
        lines << "Findings (#{notable.length}):"
        notable.each { |res| append_finding(lines, res, report, use_color) }
      end

      def append_finding(lines, res, report, use_color)
        mutation = res.mutation
        tag = format_status_tag(res.status, use_color)
        extra = res.implied_by ? " (implied by ##{res.implied_by})" : ""
        lines << ""
        lines << "  #{tag} #{mutation.subject_name} (#{mutation.operator}) at #{mutation.location}#{extra}"

        if (diff = diff_for(mutation, report))
          diff.each_line(chomp: true) { |dl| lines << "    #{format_diff_line(dl, use_color)}" }
        end

        lines << "    Error: #{res.error_message}" if res.error_message && (res.error? || res.timeout? || res.unresolved?)

        if (suggestion = suggestion_for(res))
          lines << "    Suggestion:"
          suggestion.each_line(chomp: true) { |sl| lines << "      #{sl}" }
        end
      end

      def append_killed(lines, report, use_color)
        killed = report.killed_results
        return if killed.empty?

        lines << ""
        lines << "Killed (#{killed.length}):"
        killed.each do |res|
          mutation = res.mutation
          tag = colorize("[KILLED]", :bold, :green, enabled: use_color)
          killer = res.killing_test ? " by #{res.killing_test}" : ""
          lines << "  #{tag} #{mutation.subject_name} (#{mutation.operator}) at #{mutation.location}#{killer}"
        end
      end

      def format_status_tag(status, use_color)
        color = case status
                when :survived then :red
                when :uncovered, :timeout then :yellow
                else :magenta
                end
        colorize("[#{status.to_s.upcase}]", :bold, color, enabled: use_color)
      end

      def format_diff_line(line, use_color)
        if line.start_with?("- ")
          colorize(line, :red, enabled: use_color)
        elsif line.start_with?("+ ")
          colorize(line, :green, enabled: use_color)
        else
          line
        end
      end

      def append_failure_footer(lines, report, use_color)
        return if report.passed?

        if report.min_score.positive? && report.score < report.min_score
          lines << ""
          msg = format(
            "Minimum score %<min>.2f%% not met (actual: %<actual>.2f%%).",
            min: report.min_score * 100.0,
            actual: report.score * 100.0
          )
          lines << colorize(msg, :red, enabled: use_color)
        elsif report.errors.positive?
          lines << ""
          lines << colorize("#{report.errors} mutation(s) errored during execution.", :red, enabled: use_color)
        elsif report.total.positive? && report.denominator.zero? && report.unresolved.positive?
          lines << ""
          lines << colorize("No matching spec files resolved for any mutation (pass --spec, specs.mappings, or --fallback-full-suite).", :red, enabled: use_color)
        end
      end
    end
  end
end
