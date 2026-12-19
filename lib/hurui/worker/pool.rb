# frozen_string_literal: true

require_relative "process_control"

module Hurui
  module Worker
    # Persistent multi-core Zygote worker pool.
    #
    # Preloads app, specs, baseline coverage, and installed Mutant Schemata in the parent,
    # then forks persistent workers sharing memory via Copy-on-Write.
    #
    # @api private
    class Pool
      include ProcessControl

      WorkerSlot = Struct.new(:slot, :pid, :to_worker, :from_worker, :busy, :current_batch, :started_at, keyword_init: true)
      QueueItem = Data.define(:mut_id, :retries, :isolated, :pinned_slot, :respawn_after)

      def initialize(
        config:,
        integration:,
        installation:,
        mutations_by_id:,
        spec_files_by_source:,
        timeout_sec:,
        isolation: nil,
        logger: nil
      )
        @config = config
        @integration = integration
        @installation = installation
        @mutations_by_id = mutations_by_id
        @spec_files_by_source = spec_files_by_source
        @timeout_sec = timeout_sec
        @isolation = isolation || DbIsolation
        @logger = logger || Support::Logger.new(debug: config.debug?, quiet: config.quiet?)
        @workers = []
        @session_active = false
        @session_survived_count = 0
        @fail_fast_triggered = false
        @db_plan = nil
      end

      def fail_fast_triggered? = @fail_fast_triggered

      def with_session(max_workers:)
        return yield if @session_active

        ensure_fork_supported!
        worker_count = max_workers.clamp(1, @config.effective_jobs)
        @db_plan = @isolation.prepare_workers(
          worker_count: worker_count,
          copy_worker_databases: @config.database.copy_workers?,
          config: @config,
          logger: @logger
        )
        @session_active = true
        @session_survived_count = 0
        @fail_fast_triggered = false

        begin
          @isolation.before_fork(logger: @logger)
          worker_count.times { |slot| @workers << spawn_worker(slot, worker_count) }
          yield
        ensure
          shutdown_workers!
          @isolation.cleanup(@db_plan, config: @config, logger: @logger)
          @db_plan = nil
          @session_active = false
          @session_survived_count = 0
        end
      end

      def record_survived!(count = 1)
        @session_survived_count += count
        @fail_fast_triggered = true if fail_fast_reached?
      end

      def fail_fast_reached?
        limit = @config.fail_fast
        !limit.nil? && @session_survived_count >= limit
      end

      def execute(mutations, &)
        return [] if mutations.empty?

        return with_session(max_workers: mutations.length) { execute(mutations, &) } unless @session_active

        if fail_fast_reached?
          @fail_fast_triggered = true
          return []
        end

        run_dispatch_loop(mutations, &)
      end

      private

      def run_dispatch_loop(mutations, &)
        worker_count = @workers.length
        max_batch = compute_max_batch_size(mutations.length, worker_count)
        queue = order_for_locality(mutations).map { |mutation| QueueItem.new(mut_id: mutation.id, retries: 1, isolated: false, pinned_slot: nil, respawn_after: false) }
        results_by_id = {}

        until queue.empty? && @workers.none?(&:busy)
          dispatch_idle_workers(queue, max_batch, worker_count, results_by_id, &)
          busy_workers = @workers.select(&:busy)
          if busy_workers.empty?
            break if queue.empty? || fail_fast_reached?

            next
          end

          poll_and_collect(busy_workers, queue, results_by_id, worker_count, &)
          check_timeouts(queue, results_by_id, worker_count, &)
        end

        mutations.filter_map { |mutation| results_by_id[mutation.id] }
      end

      def dispatch_idle_workers(queue, max_batch, worker_count, results_by_id, &)
        if fail_fast_reached?
          @fail_fast_triggered = true
          return
        end

        @workers.each do |worker|
          break if queue.empty?
          next if worker.busy

          batch = dequeue_batch(queue, max_batch, worker_count, worker.slot)
          next if batch.empty?

          dispatch(worker, batch, queue, results_by_id, &)
        end
      end

      def poll_and_collect(busy_workers, queue, results_by_id, worker_count, &block)
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        min_remaining = busy_workers.map do |worker|
          [batch_timeout_for(worker.current_batch.length) - (now - worker.started_at), 0.01].max
        end.min

        ready, = IO.select(busy_workers.map(&:from_worker), nil, nil, min_remaining)
        ready&.each do |io|
          worker = busy_workers.find { |wk| wk.from_worker == io }
          next unless worker

          handle_worker_reply(worker, queue, results_by_id, worker_count) do |res|
            record_survived! if res.survived?
            block&.call(res)
          end
        end
      end

      def check_timeouts(queue, results_by_id, worker_count, &block)
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @workers.select(&:busy).each do |worker|
          next unless (now - worker.started_at) >= batch_timeout_for(worker.current_batch.length)

          handle_worker_timeout(worker, queue, results_by_id, worker_count) do |res|
            record_survived! if res.survived?
            block&.call(res)
          end
        end
      end

      def order_for_locality(mutations)
        return mutations if mutations.length <= 2

        grouped = Hash.new { |hash, key| hash[key] = [] }
        mutations.each { |mutation| grouped[[@spec_files_by_source[mutation.file_path], mutation.subject_name]] << mutation }
        grouped.values.flatten(1)
      end

      def compute_max_batch_size(total_mutations, worker_count)
        return 1 if @config.fail_fast

        durs = @integration.example_durations.compact
        avg_dur = durs.empty? ? 0.0 : (durs.sum / durs.length)
        return 1 if avg_dur >= 0.05

        per_worker = total_mutations.to_f / [worker_count, 1].max
        if avg_dur < 0.005 && per_worker >= 128
          16
        elsif per_worker >= 64
          8
        elsif per_worker >= 16
          4
        elsif per_worker >= 4
          2
        else
          1
        end
      end

      # Caps per-batch timeout multiplier at 3x so a single infinite loop inside a large batch
      # cannot stall a worker for 16x timeout_sec before splitting and retrying individually.
      def batch_timeout_for(count) = @timeout_sec * count.clamp(1, 3)

      def dequeue_batch(queue, max_size, worker_count, worker_slot)
        index = queue.index { |item| item.pinned_slot == worker_slot } || queue.index { |item| item.pinned_slot.nil? }
        return [] unless index

        first = queue.delete_at(index)
        return [first] if first.isolated || max_size <= 1

        guided = ((queue.length + 1).to_f / [worker_count * 2, 1].max).ceil
        target_size = guided.clamp(1, max_size)

        batch = [first]
        while batch.length < target_size
          next_idx = queue.index { |item| !item.isolated && item.pinned_slot.nil? }
          break unless next_idx

          batch << queue.delete_at(next_idx)
        end
        batch
      end

      def dispatch(worker, batch, queue, results_by_id, &)
        worker.busy = true
        worker.current_batch = batch
        worker.started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        IPC.write_frame(worker.to_worker, batch.map(&:mut_id))
      rescue Errno::EPIPE, IOError => error
        respawn_worker(worker, @workers.length)
        requeue_or_error(batch, queue, results_by_id, "Worker pipe error (#{error.class}: #{error.message})", pinned_slot: worker.slot, &)
      end

      def handle_worker_reply(worker, queue, results_by_id, total_workers, &)
        reply, ipc_error = read_worker_reply(worker)
        batch = worker.current_batch
        worker.busy = false
        worker.current_batch = nil

        if reply.nil?
          respawn_worker(worker, total_workers)
          requeue_or_error(batch, queue, results_by_id, ipc_error || "Worker crashed unexpectedly", pinned_slot: worker.slot, &)
          return
        end

        needs_respawn = process_batch_reply(batch, reply, queue, results_by_id, pinned_slot: worker.slot, &)
        requeue_isolated(batch[reply.length..], queue) if reply.length < batch.length
        respawn_worker(worker, total_workers) if needs_respawn
      end

      def read_worker_reply(worker)
        [IPC.read_frame(worker.from_worker), nil]
      rescue IPC::FrameError, IOError, SystemCallError => error
        @logger.debug("Worker #{worker.slot} IPC read failed: #{error.class}: #{error.message}")
        [nil, "Worker IPC error (#{error.class}: #{error.message})"]
      end

      def process_batch_reply(batch, reply, queue, results_by_id, pinned_slot: nil)
        needs_respawn = false
        reply.each_with_index do |raw, idx|
          item = batch[idx]
          next unless item

          mutation = @mutations_by_id[item.mut_id]
          outcome = coerce_outcome(raw)
          status = outcome.status

          if %i[poisoned transient_error].include?(status)
            needs_respawn = true
            if item.retries.positive?
              queue.unshift(item.with(retries: item.retries - 1, isolated: true, pinned_slot: pinned_slot, respawn_after: status == :poisoned))
            else
              res = build_result(mutation, :error, outcome)
              results_by_id[item.mut_id] = res
              yield(res)
            end
          else
            needs_respawn = true if item.respawn_after
            res = build_result(mutation, status, outcome)
            results_by_id[item.mut_id] = res
            yield(res)
          end
        end
        needs_respawn
      end

      def coerce_outcome(raw)
        return raw if raw.is_a?(Integration::MutationOutcome)

        Integration::MutationOutcome.new(
          status: raw[:status],
          killing_test: raw[:killing_test],
          examples_run: raw[:examples_run].to_i,
          duration: raw[:duration].to_f,
          error_message: raw[:error_message]
        )
      end

      def build_result(mutation, status, outcome)
        MutationResult.new(
          mutation: mutation,
          status: status,
          duration: outcome.duration.to_f,
          killing_test: status == :error ? nil : outcome.killing_test,
          examples_run: outcome.examples_run.to_i,
          error_message: outcome.error_message
        )
      end

      def handle_worker_timeout(worker, queue, results_by_id, total_workers)
        batch = worker.current_batch
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - worker.started_at
        respawn_worker(worker, total_workers)

        if batch.length > 1
          requeue_isolated(batch, queue)
        else
          mut_id = batch.first.mut_id
          res = MutationResult.new(
            mutation: @mutations_by_id[mut_id], status: :timeout,
            duration: elapsed, error_message: "Timed out after #{@timeout_sec.round(1)}s"
          )
          results_by_id[mut_id] = res
          yield(res)
        end
      end

      def requeue_isolated(items, queue) = items.reverse_each { |item| queue.unshift(item.with(isolated: true, pinned_slot: nil)) }

      def requeue_or_error(batch, queue, results_by_id, msg, pinned_slot: nil)
        return requeue_isolated(batch, queue) if batch.length > 1

        item = batch.first
        if item.retries.positive?
          queue.unshift(item.with(retries: item.retries - 1, isolated: true, pinned_slot: pinned_slot))
        else
          res = MutationResult.new(mutation: @mutations_by_id[item.mut_id], status: :error, error_message: msg)
          results_by_id[item.mut_id] = res
          yield(res) if block_given?
        end
      end

      def spawn_worker(slot, total_workers)
        p_read, c_write = IO.pipe
        c_read, p_write = IO.pipe
        [p_read, c_write, c_read, p_write].each(&:binmode)

        pid = Process.fork do
          close_inherited_pipes(p_read, p_write)
          Process.setpgrp
          @isolation.after_fork(worker_index: slot, total_workers: total_workers, plan: @db_plan, logger: @logger)
          silence_worker_stdio! unless @config.debug?
          worker_loop(c_read, c_write)
        ensure
          c_read.close unless c_read.closed?
          c_write.close unless c_write.closed?
          exit!(0)
        end

        c_read.close
        c_write.close
        WorkerSlot.new(slot: slot, pid: pid, to_worker: p_write, from_worker: p_read, busy: false, current_batch: nil, started_at: nil)
      end

      def respawn_worker(worker, total_workers)
        close_and_kill_worker(worker)
        fresh = spawn_worker(worker.slot, total_workers)
        worker.pid = fresh.pid
        worker.to_worker = fresh.to_worker
        worker.from_worker = fresh.from_worker
        worker.busy = false
        worker.current_batch = nil
        worker.started_at = nil
      end

      def worker_loop(read_io, write_io)
        executed_count = 0
        loop do
          ids = IPC.read_frame(read_io)
          break if ids.nil?

          batch_results = []
          ids.each do |mut_id|
            raw = execute_one_in_worker(mut_id, probe_on_kill: executed_count.positive?)
            executed_count += 1
            outcome = coerce_outcome(raw)
            batch_results << outcome
            break if %i[poisoned transient_error].include?(outcome.status)
          end

          IPC.write_frame(write_io, batch_results)
        end
      ensure
        @integration.teardown_context_hooks! if @integration.respond_to?(:teardown_context_hooks!)
      end

      def execute_one_in_worker(mut_id, probe_on_kill: true)
        mutation = @mutations_by_id[mut_id]
        spec_files = @spec_files_by_source[mutation.file_path] || []

        if @installation.schemata?(mut_id)
          run_schemata_mutation(mut_id, mutation, spec_files, probe_on_kill: probe_on_kill)
        elsif (fb = @installation.fallback_for(mut_id))
          run_fallback_mutation(fb, mutation, spec_files)
        else
          error_payload("Mutation #{mut_id} has neither Schemata nor fallback plan")
        end
      rescue SignalException, SystemExit, NoMemoryError
        raise
      rescue Exception => error # rubocop:disable Lint/RescueException
        error_payload("#{error.class}: #{error.message}")
      end

      def run_schemata_mutation(mut_id, mutation, spec_files, probe_on_kill: true)
        $__hurui_m = mut_id
        @integration.run_mutation(mutation, spec_files: spec_files, schemata_active: true, probe_on_kill: probe_on_kill)
      ensure
        $__hurui_m = 0
      end

      def run_fallback_mutation(fallback, mutation, spec_files)
        $__hurui_m = 0
        return error_payload("Could not resolve module #{fallback.namespace} for fallback mutation") unless Schemata.apply_fallback(fallback, logger: @logger)

        @integration.run_mutation(mutation, spec_files: spec_files, schemata_active: false, probe_on_kill: false)
      ensure
        Schemata.restore_fallback(fallback, logger: @logger)
      end

      def error_payload(message)
        Integration::MutationOutcome.new(status: :error, error_message: message)
      end
    end
  end
end
