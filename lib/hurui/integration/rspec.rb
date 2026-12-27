# frozen_string_literal: true

require "io/wait"
require_relative "rspec/coverage_tracker"
require_relative "rspec/example_executor"
require_relative "rspec/killer_history"

module Hurui
  module Integration
    # Clean, Rails-compatible in-memory RSpec executor.
    #
    # @api public
    class Rspec < Base
      SUPPORTED_RSPEC_VERSION = Gem::Requirement.new(">= 3.12", "< 4.0")

      class << self
        def warned_rspec_versions = (@warned_rspec_versions ||= {})
        def reset_version_warnings! = warned_rspec_versions.clear
      end

      ExampleEntry = Struct.new(:index, :id, :example, :group, :spec_file, :has_context_hooks, keyword_init: true)

      attr_reader :entries, :loaded_spec_files, :example_durations, :baseline_duration,
                  :baseline_failures

      def initialize(config = nil, subject_line_ranges: {}, isolation: nil, logger: nil)
        super()
        @config = config
        @isolation = isolation || Worker::DbIsolation
        @logger = logger || (config ? Support::Logger.new(debug: config.debug?, quiet: config.quiet?) : nil)
        @coverage = CoverageTracker.new(subject_line_ranges: subject_line_ranges, logger: @logger)
        @executor = ExampleExecutor.new(logger: @logger)
        @entries = []
        @entries_by_spec = Hash.new { |hash, key| hash[key] = [] }
        @entries_by_id = {}
        @loaded_spec_files = []
        @example_durations = []
        @baseline_failures = []
        @baseline_duration = 0.0
        @killer_history = KillerHistory.new
        @spec_indices_cache = {}
        @added_load_paths = []
      end

      def prepare(config:, subject_line_ranges: {}, isolation: nil, logger: nil)
        @config = config
        @isolation = isolation || @isolation || Worker::DbIsolation
        @logger = logger || @logger || Support::Logger.new(debug: config.debug?, quiet: config.quiet?)
        @coverage = CoverageTracker.new(subject_line_ranges: subject_line_ranges, logger: @logger)
        @executor = ExampleExecutor.new(logger: @logger)
        @spec_indices_cache.clear
        self
      end

      def line_coverage = @coverage.line_coverage
      def coverage_available? = @coverage.available?

      def covered_mutation?(mutation, spec_files:)
        return true unless @coverage.available?

        all_indices, allowed_set, = resolved_spec_indices(spec_files)
        return true if all_indices.empty?

        !@coverage.covering_examples_for(mutation, allowed_set, file_path: resolve_path(mutation.file_path)).empty?
      end

      def load_specs(spec_files)
        ENV["DISABLE_BOOTSNAP_COMPILE_CACHE"] ||= "1"
        @coverage.start! if @config.baseline?

        %w[lib spec].each do |dir|
          abs = File.expand_path(resolve_path(dir))
          next unless File.directory?(abs) && !$LOAD_PATH.include?(abs)

          $LOAD_PATH.unshift(abs)
          @added_load_paths << abs
        end

        require_rspec!
        load_preload!

        RSpec.world.reset if RSpec.respond_to?(:world) && RSpec.world.respond_to?(:reset)

        unique_files = Array(spec_files).map { |file| @coverage.canonical_path(resolve_path(file)) }.uniq.select { |file| File.exist?(file) }
        unique_files.each { |file| load(file) }
        @loaded_spec_files = unique_files

        collect_examples!
        @entries.length
      end

      def with_suite_hooks(&) = @executor.with_suite_hooks(&)

      def run_baseline_isolated(target_files:)
        Support::Platform.ensure_fork_supported!
        @isolation.before_fork(logger: @logger)
        r_io, w_io = IO.pipe
        r_io.binmode
        w_io.binmode

        pid = fork_baseline_child(r_io, w_io, target_files)
        w_io.close
        payload = read_baseline_payload_with_timeout(r_io, pid)
        child_status = reap_baseline_status(pid) if payload.nil?
        @coverage.suspend!

        apply_baseline_payload(payload, child_status: child_status)
      ensure
        r_io.close if r_io && !r_io.closed?
        w_io.close if w_io && !w_io.closed?
        reap_or_kill_child(pid) if pid && !child_status
      end

      def run_baseline(target_files:) # rubocop:disable Naming/PredicateMethod
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        abs_targets = Array(target_files).map { |file| @coverage.canonical_path(resolve_path(file)) }.uniq
        @coverage.start! unless @coverage.available?

        $__hurui_m = 0
        @baseline_failures = []

        begin
          before_cov = @coverage.snapshot(abs_targets)
          @entries.each do |entry|
            before_cov ||= @coverage.snapshot(abs_targets)
            et0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            passed, exc = @executor.run_example(entry)
            @example_durations[entry.index] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - et0

            if passed
              after_cov = @coverage.snapshot(abs_targets)
              @coverage.record_diff(entry.index, abs_targets, before_cov, after_cov)
              before_cov = after_cov
            else
              @baseline_failures << { id: entry.id, error: exc&.message || "failed" }
              before_cov = nil
            end
          end
        ensure
          @executor.teardown_context_hooks!
        end

        @coverage.suspend!
        @baseline_duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
        @baseline_failures.empty?
      end

      def run_mutation(mutation, spec_files:, schemata_active: true, probe_on_kill: true)
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        all_indices, allowed_set, any_context_hooks = resolved_spec_indices(spec_files)

        return result_hash(:unresolved, t0, error_message: "No RSpec examples found in resolved spec files") if all_indices.empty?

        covering = @coverage.covering_examples_for(mutation, allowed_set, file_path: resolve_path(mutation.file_path))
        return result_hash(:uncovered, t0) if covering.empty? && @coverage.available? && @config.mutation.skip_uncovered?

        primary = covering.empty? ? all_indices : covering
        ordered = order_candidates(primary, mutation.subject_name, mutation.line)
        state = { examples_run: 0, first_killer: nil }

        outcome = run_candidate_list(ordered, mutation, schemata_active, probe_on_kill, state, t0)
        return outcome if outcome

        return result_hash(:killed, t0, killing_test: state[:first_killer], examples_run: state[:examples_run]) if state[:first_killer]

        if covering.any? && needs_survivor_confirmation?(mutation, all_indices, covering, any_context_hooks)
          remaining = (all_indices - covering).sort_by { |idx| @example_durations[idx] || 0.0 }
          outcome = run_candidate_list(remaining, mutation, schemata_active, probe_on_kill, state, t0)
          return outcome if outcome
        end

        result_hash(:survived, t0, examples_run: state[:examples_run])
      end

      def teardown_context_hooks! = @executor.teardown_context_hooks!

      def cleanup!
        @coverage.suspend!
        @executor.teardown_context_hooks!
        @added_load_paths.each { |path| $LOAD_PATH.delete(path) }
        @added_load_paths.clear
        nil
      end

      private

      def require_rspec!
        require "rspec/core"
        check_rspec_version!
      rescue LoadError => error
        raise EnvironmentError,
              "Failed to load `rspec/core` (#{error.message}). Add `gem \"rspec\"` to your Gemfile and run via `bundle exec hurui`."
      end

      def check_rspec_version!
        return unless defined?(::RSpec::Core::Version::STRING)

        version = Gem::Version.new(::RSpec::Core::Version::STRING)
        return if SUPPORTED_RSPEC_VERSION.satisfied_by?(version) &&
                  SUPPORTED_RSPEC_VERSION.satisfied_by?(version.release)

        key = version.to_s
        return if self.class.warned_rspec_versions[key]

        self.class.warned_rspec_versions[key] = true
        @logger&.warn(
          "Untested rspec-core version #{version} (supported: #{SUPPORTED_RSPEC_VERSION}); " \
          "internal RSpec hooks may behave unexpectedly."
        )
      rescue ArgumentError
        nil
      end

      def load_preload!
        preload = @config.effective_preload
        require File.expand_path(preload) if preload && File.exist?(preload)
      end

      def baseline_timeout_sec = @config.effective_baseline_timeout

      def read_baseline_payload_with_timeout(r_io, pid)
        ready = r_io.wait_readable(baseline_timeout_sec)
        if ready.nil?
          reap_or_kill_child(pid, force: true)
          return failed_baseline_payload("Baseline timed out after #{baseline_timeout_sec.round(1)}s", duration: baseline_timeout_sec)
        end

        Worker::IPC.read_frame(r_io)
      rescue Worker::IPC::FrameError, IOError, SystemCallError => error
        @logger&.debug("Baseline IPC read failed: #{error.class}: #{error.message}")
        failed_baseline_payload("Baseline IPC error (#{error.class}: #{error.message})")
      end

      def failed_baseline_payload(message, duration: 0.0)
        {
          ok: false,
          baseline_duration: duration,
          baseline_failures: [{ id: "baseline", error: message }],
          example_durations: [],
          line_coverage: {},
          instrumented_lines: {},
          coverage_available: false
        }
      end

      def reap_or_kill_child(pid, force: false)
        return unless pid
        return Support::Platform.kill_process_group(pid) if force
        return if Support::Platform.wait_for_exit(pid, timeout: 0.3)

        Support::Platform.kill_process_group(pid)
      end

      def fork_baseline_child(r_io, w_io, target_files)
        Process.fork do
          Process.setpgrp
          r_io.close
          @isolation.after_fork(worker_index: 0, total_workers: 1, logger: @logger)
          ok = run_baseline(target_files: target_files)
          cov_state = @coverage.export_state
          payload = cov_state.merge(
            ok: ok,
            baseline_duration: @baseline_duration,
            baseline_failures: @baseline_failures,
            example_durations: @example_durations
          )
          Worker::IPC.write_frame(w_io, payload)
          w_io.close
          exit!(0)
        rescue SignalException, SystemExit, NoMemoryError
          exit!(1)
        rescue Exception => error # rubocop:disable Lint/RescueException
          write_baseline_error(w_io, error)
          exit!(1)
        end
      end

      def write_baseline_error(w_io, error)
        payload = failed_baseline_payload("#{error.class}: #{error.message}")
        begin
          Worker::IPC.write_frame(w_io, payload)
        rescue StandardError
          nil
        end
        begin
          w_io.close
        rescue StandardError
          nil
        end
      end

      def reap_baseline_status(pid, timeout: 0.3)
        return nil unless pid

        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        loop do
          waited_pid, status = Process.waitpid2(pid, Process::WNOHANG)
          return status if waited_pid
          return nil if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          sleep(0.01)
        end
      rescue Errno::ECHILD
        nil
      end

      def apply_baseline_payload(payload, child_status: nil)
        unless payload
          @baseline_failures = [{ id: "baseline", error: baseline_exit_error_message(child_status) }]
          return false
        end

        @baseline_duration = payload[:baseline_duration]
        @baseline_failures = payload[:baseline_failures]
        @example_durations = payload[:example_durations]
        @coverage.import_state!(payload)
        payload[:ok]
      end

      def baseline_exit_error_message(child_status)
        sig = child_status&.termsig
        if sig && sig == Signal.list["ABRT"] && RUBY_PLATFORM.include?("darwin")
          return "Baseline child process aborted with SIGABRT on macOS (likely Objective-C fork safety). " \
                 "Try running with OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES."
        end
        return "Baseline child process terminated by signal #{sig}" if sig

        "Baseline child process exited unexpectedly"
      end

      def run_candidate_list(indices, mutation, schemata_active, probe_on_kill, state, started_at)
        indices.each do |idx|
          entry = @entries[idx]
          state[:examples_run] += 1
          passed, exc = @executor.run_example(entry)
          next if passed

          return result_hash(:transient_error, started_at, examples_run: state[:examples_run], error_message: "#{exc.class}: #{exc.message}") if @isolation.transient_error?(exc)

          if probe_on_kill && schemata_active
            probe_ok, probe_exc = probe_clean_result(entry)
            unless probe_ok
              detail = probe_exc ? ": #{probe_exc.class}: #{probe_exc.message}" : ""
              return result_hash(:poisoned, started_at, examples_run: state[:examples_run],
                                                        error_message: "Worker state poisoned (probe failed on #{entry.id}#{detail})")
            end
          end

          record_killer(mutation.subject_name, mutation.line, idx)
          state[:first_killer] ||= entry.id
          return result_hash(:killed, started_at, killing_test: state[:first_killer], examples_run: state[:examples_run])
        end
        nil
      end

      def result_hash(status, started_at, killing_test: nil, examples_run: 0, error_message: nil)
        Integration::MutationOutcome.new(
          status: status,
          killing_test: killing_test,
          examples_run: examples_run,
          duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at,
          error_message: error_message
        )
      end

      def collect_examples!
        @entries.clear
        @entries_by_spec.clear
        @entries_by_id.clear
        @spec_indices_cache.clear
        @killer_history.clear

        idx = 0
        walk_groups = lambda do |group|
          ctx_hooks = @executor.group_has_context_hooks?(group)
          ancestor_files = group.parent_groups.filter_map do |ancestor|
            raw = ancestor.metadata[:absolute_file_path] || ancestor.file_path
            @coverage.canonical_path(raw) if raw
          end
          root_spec_file = ancestor_files.last

          group.examples.each do |ex|
            ex_file = @coverage.canonical_path(ex.metadata[:absolute_file_path] || ex.file_path)
            @entries << ExampleEntry.new(
              index: idx, id: ex.id, example: ex, group: group,
              spec_file: root_spec_file || ex_file, has_context_hooks: ctx_hooks
            )
            ([ex_file] + ancestor_files).uniq.each { |sf| @entries_by_spec[sf] << idx }
            @entries_by_id[ex.id] = idx
            idx += 1
          end
          group.children.each { |child| walk_groups.call(child) }
        end

        RSpec.world.example_groups.each { |group| walk_groups.call(group) }
      end

      def probe_clean_result(entry)
        prev = $__hurui_m
        $__hurui_m = 0
        @executor.run_example(entry)
      ensure
        $__hurui_m = prev
      end

      def resolved_spec_indices(spec_files)
        @spec_indices_cache[spec_files] ||= begin
          all_indices = Array(spec_files).flat_map { |file| @entries_by_spec[@coverage.canonical_path(resolve_path(file))] || [] }.uniq
          allowed_set = all_indices.to_h { |idx| [idx, true] }
          any_context_hooks = all_indices.any? { |idx| @entries[idx].has_context_hooks }
          [all_indices, allowed_set, any_context_hooks]
        end
      end

      def order_candidates(indices, subject_name, line)
        @killer_history.order(indices, subject_name, line, @example_durations)
      end

      def record_killer(subject_name, line, example_idx)
        @killer_history.record(subject_name, line, example_idx)
      end

      def needs_survivor_confirmation?(mutation, all_indices, covering, any_context_hooks)
        return false if covering.length >= all_indices.length
        return true unless @coverage.available?
        return true if mutation.line != mutation.end_line || mutation.whole_body

        any_context_hooks
      end

      def resolve_path(path) = @config.resolve_in_root(path)
    end
  end
end
