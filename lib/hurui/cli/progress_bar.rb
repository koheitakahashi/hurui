# frozen_string_literal: true

module Hurui
  class CLI
    # Terminal progress bar listener attached to {Hurui::Runner} when stderr is a TTY.
    #
    # @api private
    class ProgressBar
      def initialize(io:)
        @io = io
        @rendered = false
      end

      def on_mutation_result(_result, done:, total:)
        return unless done == total || (done % 10).zero?

        pct = total.positive? ? (done * 100.0 / total) : 100.0
        @io.print(format("\r[hurui] %<done>d/%<total>d (%<pct>.1f%%)", done: done, total: total, pct: pct))
        @io.flush
        @rendered = true
      end

      def on_execution_finish
        @io.puts if @rendered
        @rendered = false
      end
    end
  end
end
