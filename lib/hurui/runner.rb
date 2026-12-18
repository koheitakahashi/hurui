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
        next unless File.exist?(file)

        source = File.read(file)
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

      # ── Phase 1: Planning ───────────────────────────────────────────────────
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
      cache_keys_by_subject = {}
      uncached_mutations_by_subject = Hash.new { |h, k| h[k] = [] }
      id_counter = [0]

      @config.target_files.each do |file|
        unless File.exist?(file)
          raise Hurui::Error, "Target file not found: #{file}"
        end

        source = File.read(file)
        index = SourceIndex.new(source)
        sources_by_file[file] = source
        source_indices[file] = index

        subjects = SubjectExtractor.extract(file, source, source_index: index)
                                   .select { |s| @config.subject_matches_target?(s) }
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
            strict: @config.strict?,
            skip_sites: @config.skip_sites,
            skip_heredoc_literals: @config.skip_heredoc_literals?,
            probe_first: @config.probe_first?
          )
          next if muts.empty?

          if resolved_specs.empty?
            muts.each do |m|
              unresolved_results << MutationResult.new(
                mutation: m,
                status: :unresolved,
                error_message: "No matching spec file resolved for #{file}"
              )
            end
            next
          end

          if cache
            key = cache.subject_key(subject, source, resolved_specs)
            if (hit = cache.fetch(key, muts))
              cached_results.concat(hit)
              cached_count += hit.length
              next
            end
            cache_keys_by_subject[subject.name] = key
          end

          all_mutations.concat(muts)
          uncached_mutations_by_subject[subject.name] = muts
        end
      end

      # Build Schemata plans across all files with uncached mutations
      merged_plan = build_merged_schemata_plan(sources_by_file, subjects_by_file, all_mutations)
      subjects_by_file.each_value { |list| list.each(&:strip_ast!) }

      phases[:planning] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

      if all_mutations.empty?
        total_dur = Process.clock_gettime(Process::CLOCK_MONOTONIC) - total_t0
        return RunReport.new(
          results: cached_results + unresolved_results,
          duration: total_dur,
          phases: phases,
          source_indices: source_indices,
          cached_count: cached_count
        )
      end

      # ── Phase 2: Load Specs & Baseline ──────────────────────────────────────
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      active_files = all_mutations.map(&:file_path).uniq
      unique_specs = active_files.flat_map { |f| spec_files_by_source[f] || [] }.uniq

      subject_line_ranges = {}
      subjects_by_file.each_value do |list|
        list.each { |s| subject_line_ranges[s.name] = s.line_range }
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
            baseline_failed: true,
            baseline_error: err_msg
          )
        end
      else
        phases[:baseline] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      end

      # ── Phase 3: Install Schemata & Execute in Persistent Zygote Pool ───────
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      installed_ids = Schemata.install!(merged_plan)

      mutations_by_id = all_mutations.each_with_object({}) { |m, h| h[m.id] = m }
      worker_count = [@config.jobs, all_mutations.length].min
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

      executed_results = execute_with_optional_probe(pool, all_mutations)

      if cache
        by_subject = executed_results.group_by { |r| r.mutation.subject_name }
        by_subject.each do |subj_name, subj_results|
          key = cache_keys_by_subject[subj_name]
          expected = uncached_mutations_by_subject[subj_name]
          next unless key && expected && subj_results.length == expected.length

          cache.store(key, subj_results)
        end
      end

      phases[:execution] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      total_dur = Process.clock_gettime(Process::CLOCK_MONOTONIC) - total_t0

      RunReport.new(
        results: cached_results + executed_results + unresolved_results,
        duration: total_dur,
        phases: phases,
        source_indices: source_indices,
        cached_count: cached_count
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

      probes, regular = all_mutations.partition { |m| m.operator == :method_body_raise }
      probe_results = pool.execute(probes, &progress_cb)

      surviving_probe_subjects = {}
      probe_results.each do |r|
        surviving_probe_subjects[r.mutation.subject_name] = r.mutation.id if r.survived? || r.uncovered?
      end

      implied = []
      to_run = []
      regular.each do |m|
        if (probe_id = surviving_probe_subjects[m.subject_name])
          r = MutationResult.new(mutation: m, status: :survived, implied_by: probe_id)
          implied << r
          progress_cb.call(r)
        else
          to_run << m
        end
      end

      regular_results = pool.execute(to_run, &progress_cb)
      @stderr.puts if show_progress
      probe_results + implied + regular_results
    end

    def render_progress(done, total)
      pct = total > 0 ? (done * 100.0 / total) : 100.0
      @stderr.print(format("\r[hurui] %d/%d (%.1f%%)", done, total, pct))
      @stderr.flush
    end
  end
end
