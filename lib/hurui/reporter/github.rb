# frozen_string_literal: true

module Hurui
  module Reporter
    # GitHub Actions workflow command reporter (`--format github`).
    # Emits inline PR annotations (`::warning` / `::error`) on surviving, uncovered,
    # timed-out, and errored mutations, plus a summary annotation.
    #
    # @api public
    class Github < Base
      def structured? = true

      def render(report, color: false)
        _ = color
        lines = []

        if report.baseline_failed?
          lines << "::error title=Hurui Baseline Failed::#{escape_data(report.baseline_error.to_s)}"
          return "#{lines.join("\n")}\n"
        end

        notable_results(report).each { |res| lines << format_annotation(res, report) }
        lines << format_summary_annotation(report)
        "#{lines.join("\n")}\n"
      end

      private

      def format_summary_annotation(report)
        summary = "Score: #{formatted_score(report)} | Total: #{report.total} | Killed: #{report.killed} | " \
                  "Survived: #{report.survived} | Uncovered: #{report.uncovered} | " \
                  "Timeout: #{report.timeouts} | Error: #{report.errors}"

        if report.passed?
          "::notice title=Hurui Mutation Report::#{escape_data(summary)}"
        elsif report.fail_fast_triggered?
          limit = report.fail_fast_limit || @config.fail_fast
          suffix = limit ? " (fail_fast: #{limit})" : ""
          "::error title=Hurui Fail-Fast Triggered::#{escape_data("#{summary}#{suffix}")}"
        elsif report.errors.positive?
          "::error title=Hurui Execution Errors::#{escape_data(summary)}"
        elsif report.total.positive? && report.denominator.zero? && report.unresolved.positive?
          "::error title=Hurui Unresolved Specs::#{escape_data(summary)}"
        else
          min_pct = format("%.2f%%", report.min_score * 100.0)
          "::error title=Hurui Minimum Score Not Met::#{escape_data("#{summary} (min_score: #{min_pct})")}"
        end
      end

      def format_annotation(res, report)
        mutation = res.mutation
        level = res.error? ? "error" : "warning"
        title = "[#{res.status.to_s.upcase}] #{mutation.subject_name} (#{mutation.operator})"

        parts = []
        if (diff = diff_for(mutation, report))
          parts << diff
        end
        parts << "Error: #{res.error_message}" if res.error_message && (res.error? || res.timeout? || res.unresolved?)
        if (suggestion = suggestion_for(res))
          parts << "Suggestion:\n#{suggestion}"
        end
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
