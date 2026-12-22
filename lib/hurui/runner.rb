# frozen_string_literal: true

require_relative "runner/planner"

module Hurui
  # Orchestrates planning, baseline/coverage collection, Mutant Schemata installation,
  # incremental caching, probe-first short-circuiting, and multi-core Zygote execution.
  #
  # @api public
  class Runner
    def initialize(config:, stderr: $stderr, integration: nil, listener: nil, on_progress: nil, isolation: nil)
      @config = config
      @stderr = stderr
      @logger = Support::Logger.new(io: stderr, debug: config.debug?, quiet: config.quiet?)
      @integration = integration
      @listener = listener
      @on_progress = on_progress
      @isolation = isolation || Worker::DbIsolation
      PluginLoader.load!(config.require, root: config.root) unless config.require.empty?
      @planner = Planner.new(config: config, logger: @logger)
    end

    def extract_subjects
      @planner.extract_subjects
    end

    def call
      total_t0 = now
      phases = { planning: 0.0, baseline: 0.0, execution: 0.0 }

      t0 = now
      ctx = @planner.build
      phases[:planning] = now - t0

      return build_empty_report(ctx, phases, total_t0) if ctx.all_mutations.empty?

      t0 = now
      runner = build_integration(ctx)
      uncovered_results = nil
      executed_results = nil
      fail_fast_triggered = false
      begin
        active_files = load_specs_for_run(runner, ctx)
        with_suite_hooks(runner) do
          baseline_report = run_baseline(runner, active_files, ctx, phases, t0, total_t0)
          return baseline_report if baseline_report

          t0 = now
          uncovered_results, runnable_mutations = filter_uncovered(runner, ctx)
          executed_results, fail_fast_triggered = execute_mutations(runner, ctx, runnable_mutations)
        end
      ensure
        runner.cleanup! if runner.respond_to?(:cleanup!)
      end
      ordered_executed = order_results(ctx.all_mutations, uncovered_results, executed_results)
      persist_cache(ctx, ordered_executed)

      phases[:execution] = now - t0
      RunReport.new(
        results: ctx.cached_results + ordered_executed + ctx.unresolved_results,
        duration: now - total_t0,
        phases: phases,
        source_indices: ctx.source_indices,
        disabled_count: ctx.disabled_count,
        cached_count: ctx.cached_count,
        fail_fast_triggered: fail_fast_triggered,
        fail_fast_limit: @config.fail_fast,
        min_score: @config.min_score
      )
    end

    private

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def build_empty_report(ctx, phases, total_t0)
      RunReport.new(
        results: ctx.cached_results + ctx.unresolved_results,
        duration: now - total_t0,
        phases: phases,
        source_indices: ctx.source_indices,
        disabled_count: ctx.disabled_count,
        cached_count: ctx.cached_count,
        min_score: @config.min_score
      )
    end

    def build_integration(ctx)
      subject_line_ranges = {}
      ctx.subjects_by_file.each do |file, list|
        list.each { |subj| subject_line_ranges[[file, subj.name]] = subj.line_range }
      end

      if @integration && !@integration.is_a?(Symbol) && !@integration.is_a?(String)
        prepare_custom_integration(@integration, subject_line_ranges)
        return @integration
      end

      name = @integration || @config.integration
      Integration::Registry.fetch(
        name,
        config: @config,
        subject_line_ranges: subject_line_ranges,
        isolation: @isolation,
        logger: @logger
      )
    end

    def prepare_custom_integration(instance, subject_line_ranges)
      Integration::Registry.prepare_instance(
        instance,
        config: @config,
        subject_line_ranges: subject_line_ranges,
        isolation: @isolation,
        logger: @logger
      )
    end

    def load_specs_for_run(runner, ctx)
      active_files = ctx.all_mutations.map(&:file_path).uniq
      unique_specs = active_files.flat_map { |file| ctx.spec_files_by_source[file] || [] }.uniq
      runner.load_specs(unique_specs)
      active_files
    end

    def with_suite_hooks(runner, &)
      return yield unless runner.respond_to?(:with_suite_hooks)

      runner.with_suite_hooks(&)
    end

    def run_baseline(runner, active_files, ctx, phases, phase_start, total_t0)
      unless @config.baseline?
        phases[:baseline] = now - phase_start
        return nil
      end

      baseline_ok = runner.run_baseline_isolated(target_files: active_files)
      phases[:baseline] = now - phase_start
      return nil if baseline_ok

      failures = runner.baseline_failures || []
      first_fail = failures.first
      detail = first_fail ? "; first: #{first_fail[:id]} — #{first_fail[:error]}" : ""
      err_msg = "Baseline test suite failed (#{failures.length} failure(s))#{detail}"
      RunReport.new(
        results: [],
        duration: now - total_t0,
        phases: phases,
        source_indices: ctx.source_indices,
        disabled_count: ctx.disabled_count,
        baseline_failed: true,
        baseline_error: err_msg,
        min_score: @config.min_score
      )
    end

    def filter_uncovered(runner, ctx)
      return [[], ctx.all_mutations] unless @config.mutation.skip_uncovered? && runner.coverage_available? && !@config.mutation.probe_first?

      uncovered = []
      runnable = []
      ctx.all_mutations.each do |mutation|
        specs = ctx.spec_files_by_source[mutation.file_path] || []
        if runner.covered_mutation?(mutation, spec_files: specs)
          runnable << mutation
        else
          uncovered << MutationResult.new(mutation: mutation, status: :uncovered)
        end
      end
      [uncovered, runnable]
    end

    def execute_mutations(runner, ctx, runnable_mutations)
      return [[], false] if runnable_mutations.empty?

      merged_plan = build_merged_schemata_plan(ctx.sources_by_file, ctx.subjects_by_file, runnable_mutations)
      mutations_by_id = runnable_mutations.to_h { |mutation| [mutation.id, mutation] }
      installation = Schemata.install!(merged_plan, mutations_by_id: mutations_by_id, logger: @logger, root: @config.root)

      begin
        worker_count = [@config.effective_jobs, runnable_mutations.length].min
        timeout_sec = @config.effective_timeout(runner.baseline_duration, worker_count: worker_count)

        pool = Worker::Pool.new(
          config: @config,
          integration: runner,
          installation: installation,
          mutations_by_id: mutations_by_id,
          spec_files_by_source: ctx.spec_files_by_source,
          timeout_sec: timeout_sec,
          isolation: @isolation,
          logger: @logger
        )

        results = execute_with_optional_probe(pool, runnable_mutations)
        [results, pool.fail_fast_triggered?]
      ensure
        Schemata.uninstall!(merged_plan, installation: installation, logger: @logger)
      end
    end

    def order_results(all_mutations, uncovered_results, executed_results)
      results_by_id = {}
      uncovered_results.each { |res| results_by_id[res.mutation.id] = res }
      executed_results.each { |res| results_by_id[res.mutation.id] = res }
      all_mutations.filter_map { |mutation| results_by_id[mutation.id] }
    end

    def persist_cache(ctx, ordered_executed)
      return unless ctx.cache

      stored = false
      ordered_executed.group_by { |res| ctx.subject_id_by_mutation[res.mutation.id] }.each do |subject_id, subj_results|
        key = ctx.cache_keys_by_subject[subject_id]
        expected = ctx.uncached_mutations_by_subject[subject_id]
        next unless key && expected && subj_results.length == expected.length

        ctx.cache.store(key, subj_results, subject_start_offset: ctx.subject_start_offsets[subject_id] || 0)
        stored = true
      end
      ctx.cache.prune! if stored
    end

    def build_merged_schemata_plan(sources_by_file, subjects_by_file, all_mutations)
      compiled_methods = []
      schemata_ids = {}
      fallbacks = {}

      all_mutations.group_by(&:file_path).each do |file, file_muts|
        plan = Schemata.build(
          source: sources_by_file[file],
          subjects: subjects_by_file[file] || [],
          mutations: file_muts
        )
        compiled_methods.concat(plan.compiled_methods)
        schemata_ids.merge!(plan.schemata_ids)
        fallbacks.merge!(plan.fallbacks)
      end

      Schemata::Plan.new(compiled_methods: compiled_methods, schemata_ids: schemata_ids, fallbacks: fallbacks)
    end

    def execute_with_optional_probe(pool, all_mutations)
      total = all_mutations.length
      done = 0

      progress_cb = lambda do |res|
        done += 1
        notify_progress(res, done, total)
      end

      if @config.mutation.probe_first?
        execute_probe_then_regular(pool, all_mutations, progress_cb)
      else
        pool.execute(all_mutations, &progress_cb)
      end
    ensure
      safe_listener_call(:on_execution_finish)
    end

    def execute_probe_then_regular(pool, all_mutations, progress_cb)
      probes, regular = all_mutations.partition { |mutation| mutation.operator == :method_body_raise }
      probe_results = nil
      implied = []
      regular_results = nil

      pool.with_session(max_workers: all_mutations.length) do
        probe_results = pool.execute(probes, &progress_cb)

        surviving_probes = {}
        probe_results.each do |res|
          key = [res.mutation.file_path, res.mutation.subject_name]
          surviving_probes[key] = [res.mutation.id, res.status] if res.survived? || res.uncovered?
        end

        to_run = []
        regular.each do |mutation|
          if (probe_info = surviving_probes[[mutation.file_path, mutation.subject_name]])
            probe_id, probe_status = probe_info
            res = MutationResult.new(mutation: mutation, status: probe_status, implied_by: probe_id)
            implied << res
            pool.record_survived! if probe_status == :survived
            progress_cb.call(res)
          else
            to_run << mutation
          end
        end

        regular_results = pool.execute(to_run, &progress_cb)
      end

      probe_results + implied + regular_results
    end

    def notify_progress(result, done, total)
      safe_listener_call(:on_mutation_result, result, done: done, total: total)
      return unless @on_progress

      @on_progress.call(done: done, total: total, result: result)
    rescue StandardError => error
      @logger.debug("on_progress callback failed: #{error.class}: #{error.message}")
    end

    def safe_listener_call(method_name, *, **)
      return unless @listener.respond_to?(method_name)

      @listener.public_send(method_name, *, **)
    rescue StandardError => error
      @logger.debug("Listener##{method_name} failed: #{error.class}: #{error.message}")
    end
  end
end
