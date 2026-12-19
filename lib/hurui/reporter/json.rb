# frozen_string_literal: true

require "json"

module Hurui
  module Reporter
    # Structured JSON reporter for CI pipelines, PR comments, and AI reviewers.
    # Shares the canonical schema defined by {Hurui::RunReport#to_h}.
    #
    # @api public
    class Json < Base
      def structured? = true

      def render(report, color: false)
        _ = color
        payload = report.to_h(
          include_killed: @config.reporting.include_killed?,
          include_diff: true,
          include_suggestion: @config.reporting.suggest_tests?
        )
        "#{JSON.pretty_generate(payload)}\n"
      end
    end
  end
end
