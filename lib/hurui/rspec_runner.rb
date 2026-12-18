# frozen_string_literal: true

require "coverage"

module Hurui
  # Clean, Rails-compatible in-memory RSpec executor.
  #
  # Design principles:
  #   - Loads resolved spec files ONCE (eliminates per-mutation RSpec::Core::Runner reload)
  #   - Executes examples via RSpec's official `example.run(instance, reporter)` API so
  #     rspec-rails, let/subject, before/after/around hooks, rspec-mocks, VCR, DatabaseCleaner,
  #     and custom RSpec extensions all work with full fidelity.
  #   - Collects baseline verdicts, per-example durations, and per-example line coverage in
  #     a single pass (cooperating cleanly with SimpleCov when active), then suspends Coverage
  #     during mutation replay.
  #   - Uses killer-first + fastest-first ordering, stop-on-kill, survivor confirmation, and
  #     `$__hurui_m = 0` self-healing state-contamination probes.
  class RspecRunner
    ExampleEntry = Struct.new(:index, :id, :example, :group, :spec_file, :has_context_hooks, keyword_init: true)

    class NullReporter
      def example_started(_example) = nil
      def example_passed(_example) = nil
      def example_failed(_example) = nil
      def example_pending(_example) = nil
      def example_finished(_example) = nil
      def example_group_started(_group) = nil
      def example_group_finished(_group) = nil
      def message(_msg) = nil
      def deprecation(*_args, **_kwargs) = nil
      def publish(_event, **_args) = nil

      def method_missing(_name, *_args, **_kwargs, &)
        nil
      end

      def respond_to_missing?(_name, _include_private = false)
        true
      end
    end

    attr_reader :entries, :loaded_spec_files, :example_durations, :baseline_duration,
                :baseline_failures, :line_coverage

    def initialize(config, subject_line_ranges: {})
      @config = config
      @subject_line_ranges = subject_line_ranges
      @null_reporter = NullReporter.new
      @entries = []
      @entries_by_spec = Hash.new { |h, k| h[k] = [] }
      @entries_by_id = {}
      @loaded_spec_files = []
      @example_durations = []
      @baseline_failures = []
      @baseline_duration = 0.0
      # { abs_source_path => { line_number => [example_indices] } }
      @line_coverage = Hash.new { |h, k| h[k] = Hash.new { |h2, k2| h2[k2] = [] } }
      # { abs_source_path => { line_number => true } } for lines Ruby's Coverage instrumented (non-nil)
      @instrumented_lines = Hash.new { |h, k| h[k] = {} }
      @coverage_available = false
      @started_coverage = false
      @kill_history = Hash.new { |h, k| h[k] = [] }
      @line_kill_history = Hash.new { |h, k| h[k] = [] }
      @canonical_path_cache = {}
      @coverage_key_map = {}
      @spec_indices_cache = {}
      @active_context_stack = []
    end

    def coverage_available?
      @coverage_available
    end

    # Returns true if `mutation` is covered by at least one example in `spec_files`
    # (or if coverage is unavailable / no examples are resolved so the caller handles it).
    def covered_mutation?(mutation, spec_files:)
      return true unless @coverage_available

      all_indices, allowed_set, = resolved_spec_indices(spec_files)
      return true if all_indices.empty?

      !covering_examples_for(mutation, allowed_set).empty?
    end

    def load_specs(spec_files)
      # Disable Bootsnap's ISeq compile cache before starting Coverage so Rails apps
      # with `bootsnap/setup` do not raise `should not compile with coverage`.
      ENV["DISABLE_BOOTSNAP_COMPILE_CACHE"] ||= "1"

      # Start Ruby Coverage BEFORE loading preload & spec files so target source files
      # are instrumented when required/autoloaded.
      start_coverage!

      %w[lib spec].each do |dir|
        abs = File.expand_path(dir)
        $LOAD_PATH.unshift(abs) if File.directory?(abs) && !$LOAD_PATH.include?(abs)
      end

      require "rspec/core"

      preload = @config.effective_preload
      require File.expand_path(preload) if preload && File.exist?(preload)

      # Reset RSpec world cleanly so only requested spec files are registered.
      RSpec.world.reset if RSpec.respond_to?(:world) && RSpec.world.respond_to?(:reset)
      RSpec.configuration.reporter = @null_reporter if RSpec.configuration.respond_to?(:reporter=)

      unique_files = Array(spec_files).map { |f| canonical_path(f) }.uniq.select { |f| File.exist?(f) }
      unique_files.each { |f| load(f) }
      @loaded_spec_files = unique_files

      collect_examples!
      run_before_suite_hooks!
      @entries.length
    end

    # Runs baseline inside an isolated forked child process so C libraries with
    # non-fork-safe background thread pools (e.g., libvips/GLib, concurrent-ruby,
    # gRPC, Pdfium) and test side effects NEVER contaminate the Zygote parent before
    # persistent workers are forked.
    def run_baseline_isolated(target_files:)
      DbIsolation.before_fork
      r_io, w_io = IO.pipe
      r_io.binmode
      w_io.binmode

      pid = Process.fork do
        r_io.close
        DbIsolation.after_fork(worker_index: 0, total_workers: 1)
        ok = run_baseline(target_files: target_files)
        plain_cov = {}
        @line_coverage.each { |f, m| plain_cov[f] = {}.merge(m) }
        plain_inst = {}
        @instrumented_lines.each { |f, m| plain_inst[f] = {}.merge(m) }
        payload = {
          ok: ok,
          baseline_duration: @baseline_duration,
          baseline_failures: @baseline_failures,
          example_durations: @example_durations,
          line_coverage: plain_cov,
          instrumented_lines: plain_inst,
          coverage_available: @coverage_available
        }
        data = Marshal.dump(payload)
        w_io.write([data.bytesize].pack("N"))
        w_io.write(data)
        w_io.flush
        w_io.close
        exit!(0)
      rescue Exception => e # rubocop:disable Lint/RescueException
        payload = {
          ok: false,
          baseline_duration: 0.0,
          baseline_failures: [{ id: "baseline", error: "#{e.class}: #{e.message}" }],
          example_durations: [],
          line_coverage: {},
          instrumented_lines: {},
          coverage_available: false
        }
        data = begin
          Marshal.dump(payload)
        rescue StandardError
          nil
        end
        if data
          begin
            w_io.write([data.bytesize].pack("N"))
          rescue StandardError
            nil
          end
          begin
            w_io.write(data)
          rescue StandardError
            nil
          end
        end
        begin
          w_io.close
        rescue StandardError
          nil
        end
        exit!(1)
      end

      w_io.close
      header = r_io.read(4)
      payload = if header && header.bytesize == 4
                  len = header.unpack1("N")
                  body = r_io.read(len)
                  body && body.bytesize == len ? Marshal.load(body) : nil # rubocop:disable Security/MarshalLoad
                end
      r_io.close
      begin
        Process.waitpid(pid)
      rescue StandardError
        nil
      end
      suspend_coverage!

      unless payload
        @baseline_failures = [{ id: "baseline", error: "Baseline child process exited unexpectedly" }]
        return false
      end

      @baseline_duration = payload[:baseline_duration]
      @baseline_failures = payload[:baseline_failures]
      @example_durations = payload[:example_durations]
      @coverage_available = payload[:coverage_available]

      @line_coverage = Hash.new { |h, k| h[k] = Hash.new { |h2, k2| h2[k2] = [] } }
      payload[:line_coverage].each do |file, lines_map|
        lines_map.each { |ln, idxs| @line_coverage[file][ln] = idxs }
      end

      @instrumented_lines = Hash.new { |h, k| h[k] = {} }
      payload[:instrumented_lines].each do |file, inst_map|
        @instrumented_lines[file] = inst_map
      end

      payload[:ok]
    end

    # Runs every loaded example once to verify green baseline, measure per-example
    # durations, and record per-example line coverage for all `target_files`.
    def run_baseline(target_files:) # rubocop:disable Naming/PredicateMethod
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      abs_targets = Array(target_files).map { |f| canonical_path(f) }.uniq
      start_coverage! unless @coverage_available

      $__hurui_m = 0
      @baseline_failures = []

      begin
        before_cov = snapshot_coverage(abs_targets)
        @entries.each do |entry|
          before_cov ||= snapshot_coverage(abs_targets)
          et0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          passed, exc = run_example_with_hooks(entry)
          dt = Process.clock_gettime(Process::CLOCK_MONOTONIC) - et0
          @example_durations[entry.index] = dt

          if passed
            after_cov = snapshot_coverage(abs_targets)
            record_coverage_diff(entry.index, abs_targets, before_cov, after_cov)
            before_cov = after_cov
          else
            @baseline_failures << { id: entry.id, error: exc&.message || "failed" }
            before_cov = nil
          end
        end
      ensure
        teardown_context_hooks!
      end

      suspend_coverage!
      @baseline_duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      @baseline_failures.empty?
    end

    # Executes a single mutation inside the current process (assuming the mutation
    # is already active via `$__hurui_m = id` or fallback `def` eval).
    #
    # Returns a compact Hash:
    #   { status: :killed | :survived | :uncovered | :poisoned | :transient_error,
    #     killing_test: String | nil,
    #     examples_run: Integer,
    #     duration: Float,
    #     error_message: String | nil }
    def run_mutation(mutation, spec_files:, schemata_active: true, probe_on_kill: true)
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      all_indices, allowed_set, any_context_hooks = resolved_spec_indices(spec_files)

      if all_indices.empty?
        return {
          status: :unresolved,
          killing_test: nil,
          examples_run: 0,
          duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0,
          error_message: "No RSpec examples found in resolved spec files"
        }
      end

      covering = covering_examples_for(mutation, allowed_set)

      if covering.empty? && @coverage_available && @config.skip_uncovered?
        return {
          status: :uncovered,
          killing_test: nil,
          examples_run: 0,
          duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0,
          error_message: nil
        }
      end

      primary = covering.empty? ? all_indices : covering
      ordered = order_candidates(primary, mutation.subject_name, mutation.line)
      examples_run = 0

      ordered.each do |idx|
        entry = @entries[idx]
        examples_run += 1
        passed, exc = run_example_with_hooks(entry)
        next if passed

        if DbIsolation.transient_error?(exc)
          return {
            status: :transient_error,
            killing_test: nil,
            examples_run: examples_run,
            duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0,
            error_message: "#{exc.class}: #{exc.message}"
          }
        end

        # Verify with `$__hurui_m = 0` probe when Schemata is active to rule out state poisoning.
        if probe_on_kill && schemata_active && !probe_clean?(entry)
          return {
            status: :poisoned,
            killing_test: nil,
            examples_run: examples_run,
            duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0,
            error_message: "Worker state poisoned (probe failed on #{entry.id})"
          }
        end

        record_killer(mutation.subject_name, mutation.line, idx)
        if @config.stop_on_kill?
          return {
            status: :killed,
            killing_test: entry.id,
            examples_run: examples_run,
            duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0,
            error_message: nil
          }
        end
      end

      # Confirmation pass on remaining non-covering examples when single-line proof does not apply.
      if covering.any? && needs_survivor_confirmation?(mutation, all_indices, covering, any_context_hooks)
        remaining = all_indices - covering
        remaining.sort_by! { |i| @example_durations[i] || 0.0 }
        remaining.each do |idx|
          entry = @entries[idx]
          examples_run += 1
          passed, exc = run_example_with_hooks(entry)
          next if passed

          if DbIsolation.transient_error?(exc)
            return {
              status: :transient_error,
              killing_test: nil,
              examples_run: examples_run,
              duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0,
              error_message: "#{exc.class}: #{exc.message}"
            }
          end

          if probe_on_kill && schemata_active && !probe_clean?(entry)
            return {
              status: :poisoned,
              killing_test: nil,
              examples_run: examples_run,
              duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0,
              error_message: "Worker state poisoned (probe failed on #{entry.id})"
            }
          end

          record_killer(mutation.subject_name, mutation.line, idx)
          return {
            status: :killed,
            killing_test: entry.id,
            examples_run: examples_run,
            duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0,
            error_message: nil
          }
        end
      end

      {
        status: :survived,
        killing_test: nil,
        examples_run: examples_run,
        duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0,
        error_message: nil
      }
    end

    # Tears down any active `before(:context)`/`after(:context)` groups cleanly
    # (called at end of baseline and before a worker process exits).
    def teardown_context_hooks!
      while (grp = @active_context_stack.pop)
        begin
          grp.run_after_context_hooks(grp.new)
        rescue StandardError
          nil
        end
      end
    end

    private

    def run_before_suite_hooks!
      cfg = RSpec.configuration
      return unless cfg.respond_to?(:run_suite_hooks, true)

      before_hooks = cfg.instance_variable_get(:@before_suite_hooks)
      return if before_hooks.nil? || before_hooks.empty?

      prev_scope = RSpec.current_scope
      RSpec.current_scope = :before_suite_hook
      cfg.send(:run_suite_hooks, "a `before(:suite)` hook", before_hooks)
    ensure
      RSpec.current_scope = prev_scope || :suite
    end

    def collect_examples!
      @entries.clear
      @entries_by_spec.clear
      @entries_by_id.clear
      @spec_indices_cache.clear

      idx = 0
      walk_groups = lambda do |group|
        ctx_hooks = group_has_context_hooks?(group)
        ancestor_files = group.parent_groups.filter_map do |g|
          raw = g.metadata[:absolute_file_path] || g.file_path
          canonical_path(raw) if raw
        end
        root_spec_file = ancestor_files.last

        group.examples.each do |ex|
          ex_file = canonical_path(ex.metadata[:absolute_file_path] || ex.file_path)
          spec_file = root_spec_file || ex_file
          entry = ExampleEntry.new(
            index: idx,
            id: ex.id,
            example: ex,
            group: group,
            spec_file: spec_file,
            has_context_hooks: ctx_hooks
          )
          @entries << entry
          ([ex_file] + ancestor_files).uniq.each do |sf|
            @entries_by_spec[sf] << idx
          end
          @entries_by_id[ex.id] = idx
          idx += 1
        end
        group.children.each { |child| walk_groups.call(child) }
      end

      RSpec.world.example_groups.each { |g| walk_groups.call(g) }
    end

    def group_has_context_hooks?(group)
      hooks = group.hooks
      return false unless hooks

      ancestors = group.parent_groups
      ancestors.any? do |g|
        h = g.hooks
        next false unless h

        before_hooks = begin
          h.send(:hooks_for, :before, :context)
        rescue StandardError
          []
        end
        after_hooks = begin
          h.send(:hooks_for, :after, :context)
        rescue StandardError
          []
        end
        !before_hooks.empty? || !after_hooks.empty?
      end
    rescue StandardError
      true
    end

    def transition_context_stack!(entry)
      target = entry.has_context_hooks ? entry.group.parent_groups.reverse : []
      common = 0
      common += 1 while common < @active_context_stack.length && common < target.length && @active_context_stack[common] == target[common]

      while @active_context_stack.length > common
        grp = @active_context_stack.pop
        grp.run_after_context_hooks(grp.new)
      end

      while @active_context_stack.length < target.length
        grp = target[@active_context_stack.length]
        grp.run_before_context_hooks(grp.new)
        @active_context_stack << grp
      end
    end

    def run_example_with_hooks(entry)
      transition_context_stack!(entry) if entry.has_context_hooks || !@active_context_stack.empty?
      run_example_raw(entry)
    rescue Exception => e # rubocop:disable Lint/RescueException
      [false, e]
    end

    def run_example_raw(entry)
      ex = entry.example
      reset_example!(ex)
      instance = entry.group.new
      if entry.has_context_hooks && entry.group.respond_to?(:set_ivars) && entry.group.respond_to?(:before_context_ivars)
        entry.group.set_ivars(instance, entry.group.before_context_ivars)
      end
      passed = ex.run(instance, @null_reporter)
      exc = ex.exception
      [passed && exc.nil?, exc]
    rescue Exception => e # rubocop:disable Lint/RescueException
      [false, e]
    end

    def reset_example!(example)
      example.instance_variable_set(:@exception, nil)
      example.instance_variable_set(:@execution_result, RSpec::Core::Example::ExecutionResult.new)
      example.metadata[:execution_result] = example.execution_result
      example.instance_variable_set(:@example_group_instance, nil)
    end

    def probe_clean?(entry)
      prev = $__hurui_m
      $__hurui_m = 0
      passed, = run_example_with_hooks(entry)
      passed
    ensure
      $__hurui_m = prev
    end

    def resolved_spec_indices(spec_files)
      @spec_indices_cache[spec_files] ||= begin
        all_indices = Array(spec_files).flat_map { |f| @entries_by_spec[canonical_path(f)] || [] }.uniq
        allowed_set = all_indices.to_h { |i| [i, true] }
        any_context_hooks = all_indices.any? { |i| @entries[i].has_context_hooks }
        [all_indices, allowed_set, any_context_hooks]
      end
    end

    def covering_examples_for(mutation, allowed_set)
      return [] unless @coverage_available

      abs_file = canonical_path(mutation.file_path)
      file_map = @line_coverage[abs_file]
      return [] if file_map.empty?

      found = {}
      (mutation.line..mutation.end_line).each do |ln|
        idxs = file_map[ln]
        next unless idxs

        idxs.each { |i| found[i] = true if allowed_set[i] }
      end

      # Ruby's Coverage only instruments certain lines (leaving `def` headers and continuation lines
      # of multiline calls/hashes as `nil`). If none of the mutated lines were separately instrumented,
      # inherit coverage from the nearest preceding instrumented line in the same subject (or the whole
      # subject for `def` header parameter mutations).
      if found.empty? && (subj_range = @subject_line_ranges[mutation.subject_name])
        if mutation.line == subj_range.begin
          # `def foo(x = 1)` header lines only increment at class load time, never on invocation.
          subj_range.each do |ln|
            idxs = file_map[ln]
            next unless idxs

            idxs.each { |i| found[i] = true if allowed_set[i] }
          end
        else
          inst = @instrumented_lines[abs_file]
          any_instrumented = (mutation.line..mutation.end_line).any? { |ln| inst[ln] }
          unless any_instrumented
            # Walk upward inside the subject to find the statement's instrumented start line.
            ln = mutation.line - 1
            while ln >= subj_range.begin
              if inst[ln]
                idxs = file_map[ln]
                idxs&.each { |i| found[i] = true if allowed_set[i] }
                break
              end
              ln -= 1
            end
          end
        end
      end

      found.keys
    end

    def order_candidates(indices, subject_name, line)
      return indices if indices.length <= 1

      line_killers = @line_kill_history[[subject_name, line]]
      subj_killers = @kill_history[subject_name]

      return indices.sort_by { |i| @example_durations[i] || 0.0 } if line_killers.empty? && subj_killers.empty?

      killer_rank = {}
      rank_val = 0
      line_killers.each do |idx|
        next if killer_rank.key?(idx)

        killer_rank[idx] = rank_val
        rank_val += 1
      end
      subj_killers.each do |idx|
        next if killer_rank.key?(idx)

        killer_rank[idx] = rank_val
        rank_val += 1
      end

      indices.sort_by do |i|
        rank = killer_rank[i]
        [rank ? 0 : 1, rank || 0, @example_durations[i] || 0.0]
      end
    end

    def record_killer(subject_name, line, example_idx)
      push_killer(@line_kill_history[[subject_name, line]], example_idx)
      push_killer(@kill_history[subject_name], example_idx)
    end

    def push_killer(list, example_idx)
      list.delete(example_idx)
      list.unshift(example_idx)
      list.pop if list.length > 5
    end

    # Single-line mutations with clean line coverage and no context-hooked spec groups
    # cannot be killed by examples that never execute that line.
    def needs_survivor_confirmation?(mutation, all_indices, covering, any_context_hooks)
      return false if covering.length >= all_indices.length
      return true unless @coverage_available
      return true if mutation.line != mutation.end_line
      return true if mutation.whole_body

      # If any non-covering example uses before(:context), be conservative and confirm.
      any_context_hooks
    end

    def start_coverage!
      if Coverage.running?
        @coverage_available = true
        @started_coverage = false
      else
        Coverage.start(lines: true)
        @coverage_available = true
        @started_coverage = true
      end
    rescue StandardError
      @coverage_available = false
    end

    def suspend_coverage!
      return unless @started_coverage && Coverage.respond_to?(:suspend) && Coverage.running?

      Coverage.suspend
    rescue StandardError
      nil
    end

    def snapshot_coverage(abs_targets)
      return nil unless @coverage_available

      raw = Coverage.peek_result
      snap = {}
      abs_targets.each do |path|
        key = resolve_coverage_key(raw, path)
        entry = key ? raw[key] : nil
        lines = entry.is_a?(Hash) ? entry[:lines] : entry
        snap[path] = lines&.dup
      end
      snap
    rescue StandardError
      nil
    end

    def resolve_coverage_key(raw, abs_path)
      cached = @coverage_key_map[abs_path]
      return cached if cached && raw.key?(cached)

      if raw.key?(abs_path)
        @coverage_key_map[abs_path] = abs_path
        return abs_path
      end

      # Fallback for symlinked paths (e.g. /var -> /private/var on macOS):
      # filter by suffix first so we never allocate or call File.realpath on thousands of unrelated files.
      target_base = File.basename(abs_path)
      target_suffix = "/#{target_base}"
      raw.each_key do |k|
        next unless k.end_with?(target_suffix) || k == target_base
        next unless canonical_path(k) == abs_path

        @coverage_key_map[abs_path] = k
        return k
      end
      nil
    end

    def canonical_path(path)
      @canonical_path_cache[path] ||= begin
        File.realpath(path)
      rescue StandardError
        File.expand_path(path)
      end
    end

    def record_coverage_diff(example_idx, abs_targets, before_snap, after_snap)
      return unless before_snap && after_snap

      abs_targets.each do |path|
        after = after_snap[path]
        next unless after

        before = before_snap[path]
        file_map = @line_coverage[path]
        inst_map = @instrumented_lines[path]
        after.each_with_index do |count, i|
          next if count.nil?

          inst_map[i + 1] = true
          next if count <= 0

          prev = before ? (before[i] || 0) : 0
          file_map[i + 1] << example_idx if count > prev
        end
      end
    end
  end
end
