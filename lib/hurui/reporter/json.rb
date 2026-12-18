# frozen_string_literal: true

require "json"

module Hurui
  module Reporter
    # Structured JSON reporter for CI pipelines, PR comments, and AI reviewers.
    #
    # @api public
    class Json < Base
      def structured? = true

      def render(report, io: nil)
        _ = io
        payload = {
          version: Hurui::VERSION,
          baseline_failed: report.baseline_failed,
          baseline_error: report.baseline_error,
          fail_fast_triggered: report.fail_fast_triggered?,
          passed: report.passed?(min_score: @config.min_score),
          summary: build_summary(report),
          timings: build_timings(report),
          survived: serialize_list(report.survived_results, report, include_suggestion: true),
          uncovered: serialize_list(report.uncovered_results, report, include_suggestion: true),
          timeouts: serialize_list(report.timeout_results, report),
          errors: serialize_list(report.error_results, report),
          unresolved: serialize_list(report.unresolved_results, report)
        }

        payload[:killed] = serialize_list(report.killed_results, report) if @config.include_killed?
        "#{JSON.pretty_generate(payload)}\n"
      end

      private

      def build_summary(report)
        {
          total: report.total,
          killed: report.killed,
          survived: report.survived,
          uncovered: report.uncovered,
          timeouts: report.timeouts,
          errors: report.errors,
          unresolved: report.unresolved,
          disabled: report.disabled_count,
          cached: report.cached_count,
          score: report.score.round(4),
          min_score: @config.min_score,
          duration: report.duration.round(4),
          mutations_per_second: report.mutations_per_second.round(1)
        }
      end

      def build_timings(report)
        {
          phases: {
            planning: report.phases[:planning].to_f.round(4),
            baseline: report.phases[:baseline].to_f.round(4),
            execution: report.phases[:execution].to_f.round(4)
          }
        }
      end

      def serialize_list(results, report, include_suggestion: false)
        results.map do |res|
          mutation = res.mutation
          item = {
            id: mutation.id,
            subject: mutation.subject_name,
            operator: mutation.operator.to_s,
            file: mutation.file_path,
            line: mutation.line,
            end_line: mutation.end_line,
            status: res.status.to_s,
            duration: res.duration.round(4),
            diff: diff_for(mutation, report)
          }
          item[:killing_test] = res.killing_test if res.killing_test
          item[:examples_run] = res.examples_run if res.examples_run.positive?
          item[:implied_by] = res.implied_by if res.implied_by
          item[:error] = res.error_message if res.error_message
          if include_suggestion && (suggestion = suggestion_for(res))
            item[:suggestion] = suggestion
          end
          item
        end
      end
    end
  end
end
