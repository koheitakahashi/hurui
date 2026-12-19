# frozen_string_literal: true

require "cgi/escape"
require "erb"

module Hurui
  module Reporter
    # Self-contained single-file HTML report (zero external CDN dependencies)
    # rendered via ERB templates under `lib/hurui/reporter/templates/`.
    #
    # @api public
    class Html < Base
      TEMPLATES_DIR = File.expand_path("templates", __dir__)

      def self.load_template(filename)
        path = File.join(TEMPLATES_DIR, filename)
        erb = ERB.new(File.read(path, encoding: Encoding::UTF_8), trim_mode: "-")
        erb.filename = path
        erb
      end

      REPORT_TEMPLATE = load_template("report.html.erb")
      BASELINE_TEMPLATE = load_template("baseline_failure.html.erb")

      def structured? = true

      def render(report, color: false)
        _ = color
        return BASELINE_TEMPLATE.result(binding) if report.baseline_failed?

        pct = formatted_score(report)
        passed = report.passed?
        badge_class = passed ? "badge-pass" : "badge-fail"
        badge_text = passed ? "PASS" : "FAIL"
        actionable_count = report.total - report.killed - report.timeouts
        issues_count = report.timeouts + report.errors + report.unresolved
        include_killed = @config.reporting.include_killed?
        visible_results = include_killed ? report.results : notable_results(report)
        fail_fast_limit = report.fail_fast_limit || @config.fail_fast
        _ = [pct, badge_class, badge_text, actionable_count, issues_count, include_killed, visible_results, fail_fast_limit]

        REPORT_TEMPLATE.result(binding)
      end

      private

      def escape_html(str)
        CGI.escapeHTML(str.to_s)
      end

      def render_diff_html(diff)
        return "" unless diff

        diff.each_line(chomp: true).map do |line|
          escaped = escape_html(line)
          if line.start_with?("- ")
            "<span class=\"diff-del\">#{escaped}</span>"
          elsif line.start_with?("+ ")
            "<span class=\"diff-add\">#{escaped}</span>"
          else
            escaped
          end
        end.join("\n")
      end

      def render_meta_html(res)
        parts = []
        parts << "Killed by: #{escape_html(res.killing_test)}" if res.killing_test
        parts << "Implied by probe ##{escape_html(res.implied_by)}" if res.implied_by
        parts << "Error: #{escape_html(res.error_message)}" if res.error_message
        parts << format("%.3fs", res.duration) if res.duration.positive?
        parts.empty? ? "" : "<div class=\"meta\">#{parts.join(" &middot; ")}</div>"
      end
    end
  end
end
