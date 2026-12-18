# frozen_string_literal: true

require "json"

module Hurui
  module Reporter
    # Structured JSON reporter for CI pipelines, PR comments, and AI reviewers.
    class Json
      def initialize(config:)
        @config = config
      end

      def render(report)
        payload = {
          version: Hurui::VERSION,
          baseline_failed: report.baseline_failed,
          baseline_error: report.baseline_error,
          passed: report.passed?(min_score: @config.min_score),
          summary: {
            total: report.total,
            killed: report.killed,
            survived: report.survived,
            uncovered: report.uncovered,
            timeouts: report.timeouts,
            errors: report.errors,
            unresolved: report.unresolved,
            cached: report.cached_count,
            score: report.score.round(4),
            min_score: @config.min_score,
            duration: report.duration.round(4),
            mutations_per_second: report.mutations_per_second.round(1)
          },
          timings: {
            phases: {
              planning: report.phases[:planning].to_f.round(4),
              baseline: report.phases[:baseline].to_f.round(4),
              execution: report.phases[:execution].to_f.round(4)
            }
          },
          survived: serialize_list(report.survived_results, report, include_suggestion: true),
          uncovered: serialize_list(report.uncovered_results, report, include_suggestion: true),
          timeouts: serialize_list(report.timeout_results, report),
          errors: serialize_list(report.error_results, report)
        }

        if @config.verbose?
          payload[:killed] = serialize_list(report.results.select(&:killed?), report)
        end

        JSON.pretty_generate(payload) + "\n"
      end

      private

      def serialize_list(results, report, include_suggestion: false)
        results.map do |res|
          m = res.mutation
          idx = report.source_indices[m.file_path]
          item = {
            id: m.id,
            subject: m.subject_name,
            operator: m.operator.to_s,
            file: m.file_path,
            line: m.line,
            end_line: m.end_line,
            status: res.status.to_s,
            duration: res.duration.round(4),
            diff: idx ? m.diff(idx) : nil
          }
          item[:killing_test] = res.killing_test if res.killing_test
          item[:examples_run] = res.examples_run if res.examples_run > 0
          item[:implied_by] = res.implied_by if res.implied_by
          item[:error] = res.error_message if res.error_message
          item[:suggestion] = Suggestion.for(m) if include_suggestion && @config.suggest_tests?
          item
        end
      end
    end
  end
end
