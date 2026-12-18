# frozen_string_literal: true

module Hurui
  # Aggregated report for a full `hurui run` execution.
  #
  # @api public
  class RunReport
    attr_reader :results, :duration, :phases, :source_indices, :baseline_failed,
                :baseline_error, :disabled_count, :cached_count, :fail_fast_triggered

    def initialize(
      results:,
      duration:,
      phases: {},
      source_indices: {},
      baseline_failed: false,
      baseline_error: nil,
      disabled_count: 0,
      cached_count: 0,
      fail_fast_triggered: false
    )
      @results = results
      @duration = duration
      @phases = phases
      @source_indices = source_indices
      @baseline_failed = baseline_failed
      @baseline_error = baseline_error
      @disabled_count = disabled_count
      @cached_count = cached_count
      @fail_fast_triggered = fail_fast_triggered
    end

    def total = @results.length
    def killed = @results.count(&:killed?)
    def survived = @results.count(&:survived?)
    def uncovered = @results.count(&:uncovered?)
    def timeouts = @results.count(&:timeout?)
    def errors = @results.count(&:error?)
    def unresolved = @results.count(&:unresolved?)

    def survived_results = @results.select(&:survived?)
    def uncovered_results = @results.select(&:uncovered?)
    def timeout_results = @results.select(&:timeout?)
    def error_results = @results.select(&:error?)
    def unresolved_results = @results.select(&:unresolved?)
    def killed_results = @results.select(&:killed?)

    def fail_fast_triggered? = @fail_fast_triggered ? true : false
    def baseline_failed? = @baseline_failed ? true : false

    # Standard mutation score: killed / (killed + survived + uncovered).
    # Returns 0.0 (rather than 1.0) if mutations existed but none could be evaluated
    # due to unresolved specs or runtime errors.
    def denominator
      killed + survived + uncovered
    end

    def score
      denom = denominator
      if denom.zero?
        return 0.0 if errors.positive? || unresolved.positive?

        return 1.0
      end

      killed.to_f / denom
    end

    def mutations_per_second
      @duration.positive? ? total / @duration : 0.0
    end

    def passed?(min_score: 0.0)
      return false if @baseline_failed
      return false if @fail_fast_triggered
      return false if errors.positive?
      return false if total.positive? && denominator.zero? && unresolved.positive?

      score >= min_score
    end
  end
end
