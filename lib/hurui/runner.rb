# frozen_string_literal: true

module Hurui
  # Orchestrates planning, baseline/coverage collection, Mutant Schemata installation,
  # incremental caching, probe-first short-circuiting, and multi-core Zygote execution.
  #
  # @api public
  class Runner
    PlanContext = Struct.new(
      :cache, :source_indices, :sources_by_file, :subjects_by_file,
      :spec_files_by_source, :all_mutations, :unresolved_results,
      :cached_results, :cached_count, :disabled_count,
      :cache_keys_by_subject, :uncached_mutations_by_subject, :subject_start_offsets,
      :subject_id_by_mutation,
      keyword_init: true
    )

    def initialize(config:, stderr: $stderr, integration: nil)
      @config = config
      @stderr = stderr
      @logger = Logger.new(io: stderr, debug: config.debug?, quiet: config.quiet?)
      @integration = integration
    end

    def extract_subjects
      resolved = @config.resolve_targets
      subjects = []
      resolved.target_files.each do |file|
        full = @config.resolve_in_root(file)
        raise Hurui::TargetNotFoundError, "Target file not found: #{file}" unless File.exist?(full)

        source = File.read(full)
        index = SourceIndex.new(source)
        file_ranges = resolved.line_ranges[file]
        SubjectExtractor.extract(file, source, source_index: index, logger: @logger).each do |subj|
          next unless @config.subject_matches_target?(subj)
          next unless subject_in_line_ranges?(subj, file_ranges)

          subjects << subj
        end
      end
      subjects
    end

    def call
      total_t0 = now
      phases = { planning: 0.0, baseline: 0.0, execution: 0.0 }

      t0 = now
      ctx = plan_mutations
      phases[:planning] = now - t0

      return build_empty_report(ctx, phases, total_t0) if ctx.all_mutations.empty?

      t0 = now
      runner = build_integration(ctx)
      baseline_report = load_and_run_baseline(runner, ctx, phases, t0, total_t0)
      return baseline_report if baseline_report

      t0 = now
      uncovered_results, runnable_mutations = filter_uncovered(runner, ctx)
      executed_results, fail_fast_triggered = execute_mutations(runner, ctx, runnable_mutations)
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
        min_score: @config.min_score
      )
    end

    private

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def subject_in_line_ranges?(subject, line_ranges)
      return true if line_ranges.nil? || line_ranges.empty?

      line_ranges.any? { |range| range.begin <= subject.end_line && subject.start_line <= range.end }
    end

    def plan_mutations
      resolved = @config.resolve_targets
      spec_resolver = SpecResolver.new(@config)
      cache = @config.incremental? ? Cache.new(dir: @config.cache_dir, config: @config, logger: @logger) : nil
      ctx = new_plan_context(cache)
      id_counter = [0]

      resolved.target_files.each do |file|
        plan_file(file, resolved.line_ranges[file], spec_resolver, ctx, id_counter)
      end

      ctx.subjects_by_file.each_value { |list| list.each(&:strip_ast!) }
      ctx
    end

    def new_plan_context(cache)
      PlanContext.new(
        cache: cache,
        source_indices: {},
        sources_by_file: {},
        subjects_by_file: {},
        spec_files_by_source: {},
        all_mutations: [],
        unresolved_results: [],
        cached_results: [],
        cached_count: 0,
        disabled_count: 0,
        cache_keys_by_subject: {},
        uncached_mutations_by_subject: Hash.new { |hash, key| hash[key] = [] },
        subject_start_offsets: {},
        subject_id_by_mutation: {}
      )
    end

    def plan_file(file, file_line_ranges, spec_resolver, ctx, id_counter)
      full = @config.resolve_in_root(file)
      raise Hurui::TargetNotFoundError, "Target file not found: #{file}" unless File.exist?(full)

      source = File.read(full)
      index = SourceIndex.new(source)
      ctx.sources_by_file[file] = source
      ctx.source_indices[file] = index

      extraction = SubjectExtractor.extract_with_stats(file, source, source_index: index, logger: @logger)
      ctx.disabled_count += extraction.disabled_count
      subjects = extraction.subjects.select { |subj| @config.subject_matches_target?(subj) }
      ctx.subjects_by_file[file] = subjects

      resolved_specs = spec_resolver.resolve(file)
      ctx.spec_files_by_source[file] = resolved_specs

      subjects.each do |subject|
        plan_subject(subject, file, source, index, file_line_ranges, resolved_specs, ctx, id_counter)
      end
    end

    def plan_subject(subject, file, source, index, file_line_ranges, resolved_specs, ctx, id_counter)
      muts = Mutator.generate(
        subject, source,
        source_index: index,
        line_ranges: file_line_ranges,
        id_counter: id_counter,
        light: @config.light?,
        skip_sites: @config.skip_sites,
        skip_heredoc_literals: @config.skip_heredoc_literals?,
        probe_first: @config.probe_first?,
        enable_operators: @config.enable_operators,
        disable_operators: @config.disable_operators
      )
      return if muts.empty?

      if resolved_specs.empty?
        muts.each do |mutation|
          ctx.unresolved_results << MutationResult.new(
            mutation: mutation, status: :unresolved, error_message: "No matching spec file resolved for #{file}"
          )
        end
        return
      end

      subject_id = [file, subject.name, subject.start_offset]
      ctx.subject_start_offsets[subject_id] = subject.start_offset

      if ctx.cache
        key = ctx.cache.subject_key(subject, source, resolved_specs)
        if (hit = ctx.cache.fetch(key, muts, subject_start_offset: subject.start_offset))
          ctx.cached_results.concat(hit)
          ctx.cached_count += hit.length
          return
        end
        ctx.cache_keys_by_subject[subject_id] = key
      end

      muts.each { |mutation| ctx.subject_id_by_mutation[mutation.id] = subject_id }
      ctx.all_mutations.concat(muts)
      ctx.uncached_mutations_by_subject[subject_id] = muts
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
      return @integration if @integration

      subject_line_ranges = {}
      ctx.subjects_by_file.each_value do |list|
        list.each { |subj| subject_line_ranges[subj.name] = subj.line_range }
      end
      RspecRunner.new(@config, subject_line_ranges: subject_line_ranges, logger: @logger)
    end

    def load_and_run_baseline(runner, ctx, phases, phase_start, total_t0)
      active_files = ctx.all_mutations.map(&:file_path).uniq
      unique_specs = active_files.flat_map { |file| ctx.spec_files_by_source[file] || [] }.uniq
      runner.load_specs(unique_specs)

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
      return [[], ctx.all_mutations] unless @config.skip_uncovered? && runner.coverage_available? && !@config.probe_first?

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
      installed_ids = Schemata.install!(merged_plan, mutations_by_id: mutations_by_id, logger: @logger, root: @config.root)

      begin
        worker_count = [@config.jobs, runnable_mutations.length].min
        timeout_sec = @config.effective_timeout(runner.baseline_duration, worker_count: worker_count)

        pool = WorkerPool.new(
          config: @config,
          integration: runner,
          schemata_plan: merged_plan,
          installed_schemata_ids: installed_ids,
          mutations_by_id: mutations_by_id,
          spec_files_by_source: ctx.spec_files_by_source,
          timeout_sec: timeout_sec,
          logger: @logger
        )

        results = execute_with_optional_probe(pool, runnable_mutations)
        [results, pool.fail_fast_triggered?]
      ensure
        Schemata.uninstall!(merged_plan, installed_ids: installed_ids, logger: @logger)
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

      ordered_executed.group_by { |res| ctx.subject_id_by_mutation[res.mutation.id] }.each do |subject_id, subj_results|
        key = ctx.cache_keys_by_subject[subject_id]
        expected = ctx.uncached_mutations_by_subject[subject_id]
        next unless key && expected && subj_results.length == expected.length

        ctx.cache.store(key, subj_results, subject_start_offset: ctx.subject_start_offsets[subject_id] || 0)
      end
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
      show_progress = @config.progress? && @stderr.tty?

      progress_cb = lambda do |_res|
        done += 1
        render_progress(done, total) if show_progress && (done == total || (done % 10).zero?)
      end

      unless @config.probe_first?
        res = pool.execute(all_mutations, &progress_cb)
        @stderr.puts if show_progress
        return res
      end

      execute_probe_then_regular(pool, all_mutations, progress_cb, show_progress)
    end

    def execute_probe_then_regular(pool, all_mutations, progress_cb, show_progress)
      probes, regular = all_mutations.partition { |mutation| mutation.operator == :method_body_raise }
      probe_results = nil
      implied = []
      regular_results = nil

      pool.with_session(max_workers: all_mutations.length) do
        probe_results = pool.execute(probes, &progress_cb)

        surviving_probes = {}
        probe_results.each do |res|
          surviving_probes[res.mutation.subject_name] = res.mutation.id if res.survived? || res.uncovered?
        end

        to_run = []
        regular.each do |mutation|
          if (probe_id = surviving_probes[mutation.subject_name])
            res = MutationResult.new(mutation: mutation, status: :survived, implied_by: probe_id)
            implied << res
            pool.record_survived!
            progress_cb.call(res)
          else
            to_run << mutation
          end
        end

        regular_results = pool.execute(to_run, &progress_cb)
      end

      @stderr.puts if show_progress
      probe_results + implied + regular_results
    end

    def render_progress(done, total)
      pct = total.positive? ? (done * 100.0 / total) : 100.0
      @stderr.print(format("\r[hurui] %<done>d/%<total>d (%<pct>.1f%%)", done: done, total: total, pct: pct))
      @stderr.flush
    end
  end
end
