# frozen_string_literal: true

module Hurui
  # Outcome of executing a single mutation.
  MutationResult = Data.define(
    :mutation,
    :status, # :killed, :survived, :uncovered, :timeout, :error, :unresolved
    :duration,
    :killing_test,
    :examples_run,
    :error_message,
    :implied_by
  ) do
    def initialize(
      mutation:,
      status:,
      duration: 0.0,
      killing_test: nil,
      examples_run: 0,
      error_message: nil,
      implied_by: nil
    )
      super
    end

    def killed? = status == :killed
    def survived? = status == :survived
    def uncovered? = status == :uncovered
    def timeout? = status == :timeout
    def error? = status == :error
    def unresolved? = status == :unresolved
  end

  # Aggregated report for a full `hurui run` execution.
  class RunReport
    attr_reader :results, :duration, :phases, :source_indices, :baseline_failed,
                :baseline_error, :disabled_count, :cached_count

    def initialize(
      results:,
      duration:,
      phases: {},
      source_indices: {},
      baseline_failed: false,
      baseline_error: nil,
      disabled_count: 0,
      cached_count: 0
    )
      @results = results
      @duration = duration
      @phases = phases
      @source_indices = source_indices
      @baseline_failed = baseline_failed
      @baseline_error = baseline_error
      @disabled_count = disabled_count
      @cached_count = cached_count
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

    # Standard mutation score: killed / (killed + survived + uncovered)
    def denominator
      killed + survived + uncovered
    end

    def score
      d = denominator
      d.zero? ? 1.0 : killed.to_f / d
    end

    def mutations_per_second
      @duration.positive? ? total / @duration : 0.0
    end

    def passed?(min_score: 0.0)
      return false if @baseline_failed

      score >= min_score
    end
  end
end
