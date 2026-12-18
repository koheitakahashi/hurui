# frozen_string_literal: true

module Hurui
  # Orchestrates planning, baseline/coverage collection, Mutant Schemata installation,
  # incremental caching, probe-first short-circuiting, and multi-core Zygote execution.
  class Runner
    def initialize(config:, stderr: $stderr)
      @config = config
      @stderr = stderr
    end

    def extract_subjects
      subjects = []
      @config.target_files.each do |file|
        full = @config.resolve_in_root(file)
        next unless File.exist?(full)

        source = File.read(full)
        index = SourceIndex.new(source)
        SubjectExtractor.extract(file, source, source_index: index).each do |subj|
          subjects << subj if @config.subject_matches_target?(subj)
        end
      end
      subjects
    end

    def call
      total_t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      phases = { planning: 0.0, baseline: 0.0, execution: 0.0 }

      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      spec_resolver = SpecResolver.new(@config)
      cache = @config.incremental? ? Cache.new(dir: @config.cache_dir, config: @config) : nil

      source_indices = {}
      sources_by_file = {}
      subjects_by_file = {}
      spec_files_by_source = {}
      all_mutations = []
      unresolved_results = []
      cached_results = []
      cached_count = 0
      disabled_count = 0
      cache_keys_by_subject = {}
      uncached_mutations_by_subject = Hash.new { |hash, key| hash[key] = [] }
      subject_start_offsets = {}
      subject_id_by_mutation = {}
      id_counter = [0]

      @config.target_files.each do |file|
        full = @config.resolve_in_root(file)
        raise Hurui::Error, "Target file not found: #{file}" unless File.exist?(full)

        source = File.read(full)
        index = SourceIndex.new(source)
        sources_by_file[file] = source
        source_indices[file] = index

        extraction = SubjectExtractor.extract_with_stats(file, source, source_index: index)
        disabled_count += extraction.disabled_count
        subjects = extraction.subjects.select { |subj| @config.subject_matches_target?(subj) }
        subjects_by_file[file] = subjects

        resolved_specs = spec_resolver.resolve(file)
        spec_files_by_source[file] = resolved_specs

        file_line_ranges = @config.line_ranges[file]

        subjects.each do |subject|
          muts = Mutator.generate(
            subject,
            source,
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
          next if muts.empty?

          if resolved_specs.empty?
            muts.each do |mutation|
              unresolved_results << MutationResult.new(
                mutation: mutation,
                status: :unresolved,
                error_message: "No matching spec file resolved for #{file}"
              )
            end
            next
          end

          subject_id = [file, subject.name, subject.start_offset]
          subject_start_offsets[subject_id] = subject.start_offset

          if cache
            key = cache.subject_key(subject, source, resolved_specs)
            if (hit = cache.fetch(key, muts, subject_start_offset: subject.start_offset))
              cached_results.concat(hit)
              cached_count += hit.length
              next
            end
            cache_keys_by_subject[subject_id] = key
          end

          muts.each { |mutation| subject_id_by_mutation[mutation.id] = subject_id }
          all_mutations.concat(muts)
          uncached_mutations_by_subject[subject_id] = muts
        end
      end

      subjects_by_file.each_value { |list| list.each(&:strip_ast!) }

      phases[:planning] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

      if all_mutations.empty?
        total_dur = Process.clock_gettime(Process::CLOCK_MONOTONIC) - total_t0
        return RunReport.new(
          results: cached_results + unresolved_results,
          duration: total_dur,
          phases: phases,
          source_indices: source_indices,
          disabled_count: disabled_count,
          cached_count: cached_count
        )
      end

      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      active_files = all_mutations.map(&:file_path).uniq
      unique_specs = active_files.flat_map { |file| spec_files_by_source[file] || [] }.uniq

      subject_line_ranges = {}
      subjects_by_file.each_value do |list|
        list.each { |subj| subject_line_ranges[subj.name] = subj.line_range }
      end

      rspec_runner = RspecRunner.new(@config, subject_line_ranges: subject_line_ranges)
      rspec_runner.load_specs(unique_specs)

      if @config.baseline?
        baseline_ok = rspec_runner.run_baseline_isolated(target_files: active_files)
        phases[:baseline] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

        unless baseline_ok
          first_fail = rspec_runner.baseline_failures.first
          err_msg = "Baseline test suite failed (#{rspec_runner.baseline_failures.length} failure(s)); " \
                    "first: #{first_fail[:id]} — #{first_fail[:error]}"
          total_dur = Process.clock_gettime(Process::CLOCK_MONOTONIC) - total_t0
          return RunReport.new(
            results: [],
            duration: total_dur,
            phases: phases,
            source_indices: source_indices,
            disabled_count: disabled_count,
            baseline_failed: true,
            baseline_error: err_msg
          )
        end
      else
        phases[:baseline] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      end

      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      uncovered_results = []
      runnable_mutations = all_mutations

      if @config.skip_uncovered? && rspec_runner.coverage_available? && !@config.probe_first?
        runnable_mutations = []
        all_mutations.each do |mutation|
          specs = spec_files_by_source[mutation.file_path] || []
          if rspec_runner.covered_mutation?(mutation, spec_files: specs)
            runnable_mutations << mutation
          else
            uncovered_results << MutationResult.new(mutation: mutation, status: :uncovered)
          end
        end
      end

      fail_fast_triggered = false
      executed_results = if runnable_mutations.empty?
                           []
                         else
                           merged_plan = build_merged_schemata_plan(sources_by_file, subjects_by_file, runnable_mutations)
                           mutations_by_id = runnable_mutations.to_h { |mutation| [mutation.id, mutation] }
                           installed_ids = Schemata.install!(merged_plan, mutations_by_id: mutations_by_id)

                           begin
                             worker_count = [@config.jobs, runnable_mutations.length].min
                             timeout_sec = @config.effective_timeout(rspec_runner.baseline_duration, worker_count: worker_count)

                             pool = WorkerPool.new(
                               config: @config,
                               rspec_runner: rspec_runner,
                               schemata_plan: merged_plan,
                               installed_schemata_ids: installed_ids,
                               mutations_by_id: mutations_by_id,
                               spec_files_by_source: spec_files_by_source,
                               timeout_sec: timeout_sec
                             )

                             res = execute_with_optional_probe(pool, runnable_mutations)
                             fail_fast_triggered = pool.fail_fast_triggered?
                             res
                           ensure
                             Schemata.uninstall!(merged_plan, installed_ids: installed_ids)
                           end
                         end

      results_by_id = {}
      uncovered_results.each { |result| results_by_id[result.mutation.id] = result }
      executed_results.each { |result| results_by_id[result.mutation.id] = result }
      ordered_executed = all_mutations.filter_map { |mutation| results_by_id[mutation.id] }

      if cache
        by_subject = ordered_executed.group_by { |result| subject_id_by_mutation[result.mutation.id] }
        by_subject.each do |subject_id, subj_results|
          key = cache_keys_by_subject[subject_id]
          expected = uncached_mutations_by_subject[subject_id]
          next unless key && expected && subj_results.length == expected.length

          cache.store(key, subj_results, subject_start_offset: subject_start_offsets[subject_id] || 0)
        end
      end

      phases[:execution] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      total_dur = Process.clock_gettime(Process::CLOCK_MONOTONIC) - total_t0

      RunReport.new(
        results: cached_results + ordered_executed + unresolved_results,
        duration: total_dur,
        phases: phases,
        source_indices: source_indices,
        disabled_count: disabled_count,
        cached_count: cached_count,
        fail_fast_triggered: fail_fast_triggered
      )
    end

    private

    def build_merged_schemata_plan(sources_by_file, subjects_by_file, all_mutations)
      muts_by_file = all_mutations.group_by(&:file_path)
      compiled_methods = []
      schemata_ids = {}
      fallbacks = {}

      muts_by_file.each do |file, file_muts|
        plan = Schemata.build(
          source: sources_by_file[file],
          subjects: subjects_by_file[file] || [],
          mutations: file_muts
        )
        compiled_methods.concat(plan.compiled_methods)
        schemata_ids.merge!(plan.schemata_ids)
        fallbacks.merge!(plan.fallbacks)
      end

      Schemata::Plan.new(
        compiled_methods: compiled_methods,
        schemata_ids: schemata_ids,
        fallbacks: fallbacks
      )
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

      probes, regular = all_mutations.partition { |mutation| mutation.operator == :method_body_raise }
      probe_results = nil
      implied = []
      regular_results = nil

      pool.with_session(max_workers: all_mutations.length) do
        probe_results = pool.execute(probes, &progress_cb)

        surviving_probe_subjects = {}
        probe_results.each do |result|
          surviving_probe_subjects[result.mutation.subject_name] = result.mutation.id if result.survived? || result.uncovered?
        end

        to_run = []
        regular.each do |mutation|
          if (probe_id = surviving_probe_subjects[mutation.subject_name])
            result = MutationResult.new(mutation: mutation, status: :survived, implied_by: probe_id)
            implied << result
            pool.record_survived!
            progress_cb.call(result)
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
