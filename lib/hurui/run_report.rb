# frozen_string_literal: true

module Hurui
  # Immutable aggregated report for a full `hurui run` execution.
  #
  # @api public
  class RunReport
    EMPTY_LIST = [].freeze

    attr_reader :results, :duration, :phases, :baseline_failed,
                :baseline_error, :disabled_count, :cached_count, :fail_fast_triggered,
                :fail_fast_limit, :min_score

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
      fail_fast_limit: nil,
      min_score: 0.0
    )
      @results = results.dup.freeze
      @duration = duration.to_f
      @phases = phases.transform_values(&:to_f).freeze
      @source_indices = source_indices.dup.freeze
      @baseline_failed = baseline_failed ? true : false
      @baseline_error = baseline_error&.to_s&.freeze
      @disabled_count = disabled_count
      @cached_count = cached_count
      @fail_fast_triggered = fail_fast_triggered ? true : false
      @fail_fast_limit = fail_fast_limit
      @min_score = min_score.to_f
      @by_status = @results.group_by(&:status).transform_values(&:freeze).freeze
      freeze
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

    def fail_fast_triggered? = @fail_fast_triggered
    def baseline_failed? = @baseline_failed

    # Returns the unified diff string for `mutation` when source index information is available.
    #
    # @api public
    def diff_for(mutation)
      idx = @source_indices[mutation.file_path]
      idx ? mutation.diff(idx) : nil
    end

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

    # Canonical structured Hash representation shared by Ruby API callers and {Reporter::Json}.
    #
    # @api public
    def to_h(include_killed: false, include_diff: false, include_suggestion: false)
      payload = {
        version: Hurui::VERSION,
        baseline_failed: baseline_failed?,
        baseline_error: @baseline_error,
        fail_fast_triggered: fail_fast_triggered?,
        passed: passed?,
        summary: build_summary_hash,
        phases: build_phases_hash,
        survived: serialize_results(survived_results, include_diff: include_diff, include_suggestion: include_suggestion),
        uncovered: serialize_results(uncovered_results, include_diff: include_diff, include_suggestion: include_suggestion),
        timeouts: serialize_results(timeout_results, include_diff: include_diff),
        errors: serialize_results(error_results, include_diff: include_diff),
        unresolved: serialize_results(unresolved_results, include_diff: include_diff)
      }
      payload[:killed] = serialize_results(killed_results, include_diff: include_diff) if include_killed
      payload
    end

    private

    def build_summary_hash
      {
        total: total,
        killed: killed,
        survived: survived,
        uncovered: uncovered,
        timeouts: timeouts,
        errors: errors,
        unresolved: unresolved,
        disabled: @disabled_count,
        cached: @cached_count,
        score: score.round(4),
        min_score: @min_score,
        duration: @duration.round(4),
        mutations_per_second: mutations_per_second.round(1)
      }
    end

    def build_phases_hash
      {
        planning: @phases[:planning].to_f.round(4),
        baseline: @phases[:baseline].to_f.round(4),
        execution: @phases[:execution].to_f.round(4)
      }
    end

    def serialize_results(list, include_diff: false, include_suggestion: false)
      list.map do |res|
        item = res.to_h
        item[:operator] = item[:operator].to_s
        item[:status] = item[:status].to_s
        item[:duration] = res.duration.round(4)
        item[:diff] = diff_for(res.mutation) if include_diff
        item[:suggestion] = Mutator::Suggestion.for(res.mutation) if include_suggestion && (res.survived? || res.uncovered?)
        item.compact
      end
    end
  end
end
