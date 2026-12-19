# frozen_string_literal: true

module Hurui
  # Aggregated report for a full `hurui run` execution.
  #
  # @api public
  class RunReport
    EMPTY_LIST = [].freeze

    attr_reader :results, :duration, :phases, :source_indices, :baseline_failed,
                :baseline_error, :disabled_count, :cached_count, :fail_fast_triggered, :min_score

    def initialize(
      results:,
      duration:,
      phases: {},
      source_indices: {},
      baseline_failed: false,
      baseline_error: nil,
      disabled_count: 0,
      cached_count: 0,
      fail_fast_triggered: false,
      min_score: 0.0
    )
      @results = results.dup.freeze
      @duration = duration
      @phases = phases.dup.freeze
      @source_indices = source_indices
      @baseline_failed = baseline_failed
      @baseline_error = baseline_error
      @disabled_count = disabled_count
      @cached_count = cached_count
      @fail_fast_triggered = fail_fast_triggered
      @min_score = min_score.to_f
      @by_status = @results.group_by(&:status).transform_values(&:freeze).freeze
    end

    def total = @results.length
    def killed = killed_results.length
    def survived = survived_results.length
    def uncovered = uncovered_results.length
    def timeouts = timeout_results.length
    def errors = error_results.length
    def unresolved = unresolved_results.length

    def survived_results = @by_status[:survived] || EMPTY_LIST
    def uncovered_results = @by_status[:uncovered] || EMPTY_LIST
    def timeout_results = @by_status[:timeout] || EMPTY_LIST
    def error_results = @by_status[:error] || EMPTY_LIST
    def unresolved_results = @by_status[:unresolved] || EMPTY_LIST
    def killed_results = @by_status[:killed] || EMPTY_LIST

    def fail_fast_triggered? = @fail_fast_triggered ? true : false
    def baseline_failed? = @baseline_failed ? true : false

    # Standard mutation score (PITest / Stryker convention):
    # (killed + timeouts) / (killed + timeouts + survived + uncovered).
    # Timeouts indicate infinite loops or runaway behavior caught by test execution.
    # Returns 0.0 (rather than 1.0) if mutations existed but none could be evaluated
    # due to unresolved specs or runtime errors.
    def denominator
      killed + timeouts + survived + uncovered
    end

    def score
      denom = denominator
      if denom.zero?
        return 0.0 if errors.positive? || unresolved.positive?

        return 1.0
      end

      (killed + timeouts).to_f / denom
    end

    def mutations_per_second
      @duration.positive? ? total / @duration : 0.0
    end

    def passed?(min_score: @min_score)
      return false if @baseline_failed
      return false if @fail_fast_triggered
      return false if errors.positive?
      return false if total.positive? && denominator.zero? && unresolved.positive?

      score >= min_score
    end

    def to_h
      {
        version: Hurui::VERSION,
        baseline_failed: baseline_failed?,
        baseline_error: @baseline_error,
        fail_fast_triggered: fail_fast_triggered?,
        passed: passed?,
        min_score: @min_score,
        summary: {
          total: total,
          killed: killed,
          survived: survived,
          uncovered: uncovered,
          timeouts: timeouts,
          errors: errors,
          unresolved: unresolved,
          disabled: @disabled_count,
          cached: @cached_count,
          score: score,
          duration: @duration,
          mutations_per_second: mutations_per_second
        },
        phases: @phases,
        results: @results.map(&:to_h)
      }
    end
  end
end
