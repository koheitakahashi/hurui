# frozen_string_literal: true

module Hurui
  # Persistent multi-core Zygote worker pool.
  #
  # Preloads app, specs, baseline coverage, and installed Mutant Schemata in the parent,
  # then forks persistent workers sharing memory via Copy-on-Write.
  #
  # Features:
  #   - Adaptive micro-batch IPC over Unix pipes (cuts IPC overhead drastically)
  #   - Automatic single-item degradation on mid-batch timeout, crash, or state poisoning
  #   - OS process-group timeout (SIGTERM -> SIGKILL), safe inside ActiveRecord transactions
  #   - Self-healing worker respawn on timeout, crash, or poisoned state
  class WorkerPool
    Worker = Struct.new(:slot, :pid, :to_worker, :from_worker, :busy, :current_batch, :started_at, keyword_init: true)

    def initialize(
      config:,
      rspec_runner:,
      schemata_plan:,
      installed_schemata_ids:,
      mutations_by_id:,
      spec_files_by_source:,
      timeout_sec:
    )
      @config = config
      @rspec_runner = rspec_runner
      @schemata_plan = schemata_plan
      @installed_schemata_ids = installed_schemata_ids
      @mutations_by_id = mutations_by_id
      @spec_files_by_source = spec_files_by_source
      @timeout_sec = timeout_sec
      @workers = []
      @session_active = false
      @session_survived_count = 0
      @db_plan = nil
    end

    # Keeps a single persistent worker pool and isolated DB plan alive across multiple
    # `execute` calls (e.g. `--probe-first` probe wave followed by regular mutations).
    def with_session(max_workers:)
      return yield if @session_active

      worker_count = max_workers.clamp(1, @config.jobs)
      @db_plan = DbIsolation.prepare_workers(
        worker_count: worker_count,
        copy_worker_databases: @config.copy_worker_databases?
      )
      DbIsolation.before_fork
      @session_active = true
      @session_survived_count = 0

      begin
        worker_count.times { |slot| @workers << spawn_worker(slot, worker_count) }
        yield
      ensure
        shutdown_workers!
        DbIsolation.cleanup(@db_plan)
        @db_plan = nil
        @session_active = false
        @session_survived_count = 0
      end
    end

    def record_survived!(count = 1)
      @session_survived_count += count
    end

    def fail_fast_reached?
      limit = @config.fail_fast
      !limit.nil? && @session_survived_count >= limit
    end

    # Executes `mutations` across persistent Zygote workers.
    # Yields each MutationResult to an optional block as soon as it completes (for progress/fail-fast).
    def execute(mutations, &block)
      return [] if mutations.empty?

      return with_session(max_workers: mutations.length) { execute(mutations, &block) } unless @session_active

      return [] if fail_fast_reached?

      worker_count = @workers.length
      max_batch = compute_max_batch_size(mutations.length, worker_count)

      # Group mutations by spec files & subject for worker locality (context hooks + killer cache).
      ordered_mutations = order_for_locality(mutations)
      # Queue stores [mutation_id, retries_remaining, single_only_flag]
      queue = ordered_mutations.map { |m| [m.id, 1, false] }
      results_by_id = {}

      until queue.empty? && @workers.none?(&:busy)
        # Dispatch batches to idle workers unless fail-fast already triggered
        unless fail_fast_reached?
          @workers.each do |w|
            break if queue.empty?
            next if w.busy

            batch = dequeue_batch(queue, max_batch, worker_count)
            dispatch(w, batch, queue)
          end
        end

        busy_workers = @workers.select(&:busy)
        break if busy_workers.empty?

        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        min_remaining = busy_workers.map do |w|
          limit = batch_timeout_for(w.current_batch.length)
          [limit - (now - w.started_at), 0.01].max
        end.min

        read_ios = busy_workers.map(&:from_worker)
        ready, = IO.select(read_ios, nil, nil, min_remaining)

        ready&.each do |io|
          w = busy_workers.find { |wk| wk.from_worker == io }
          next unless w

          handle_worker_reply(w, queue, results_by_id, worker_count) do |res|
            @session_survived_count += 1 if res.survived?
            yield(res) if block_given?
          end
        end

        # Check for timed-out workers
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @workers.select(&:busy).each do |w|
          limit = batch_timeout_for(w.current_batch.length)
          next unless (now - w.started_at) >= limit

          handle_worker_timeout(w, queue, results_by_id, worker_count) do |res|
            @session_survived_count += 1 if res.survived?
            yield(res) if block_given?
          end
        end
      end

      mutations.filter_map { |m| results_by_id[m.id] }
    end

    private

    def order_for_locality(mutations)
      return mutations if mutations.length <= 2

      grouped = Hash.new { |h, k| h[k] = [] }
      mutations.each do |m|
        key = [@spec_files_by_source[m.file_path], m.subject_name]
        grouped[key] << m
      end
      grouped.values.flatten(1)
    end

    def compute_max_batch_size(total_mutations, worker_count)
      return 1 if @config.fail_fast

      # For heavy Rails/DB/IO specs (>= 50ms/example), keep batch_size = 1 for optimal load balance.
      durs = @rspec_runner.example_durations.compact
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

    def batch_timeout_for(count)
      @timeout_sec * [count, 1].max
    end

    def dequeue_batch(queue, max_size, worker_count)
      first = queue.shift
      return [first] if first[2] || max_size <= 1 # single_only item

      # Guided scheduling: taper batch size smoothly as the queue drains to avoid tail stragglers.
      guided = ((queue.length + 1).to_f / [worker_count * 2, 1].max).ceil
      target_size = guided.clamp(1, max_size)

      batch = [first]
      batch << queue.shift while batch.length < target_size && !queue.empty? && !queue.first[2]
      batch
    end

    def dispatch(worker, batch, queue)
      worker.busy = true
      worker.current_batch = batch
      worker.started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      ids = batch.map(&:first)
      write_frame(worker.to_worker, ids)
    rescue Errno::EPIPE, IOError
      # Worker died before receiving work; respawn and re-queue.
      respawn_worker(worker, @workers.length)
      batch.reverse_each { |mut_id, retries, _| queue.unshift([mut_id, retries, true]) }
    end

    def handle_worker_reply(worker, queue, results_by_id, total_workers, &)
      reply = read_frame(worker.from_worker)
      batch = worker.current_batch
      worker.busy = false
      worker.current_batch = nil

      if reply.nil?
        # Unexpected worker crash (EOF / exit!)
        respawn_worker(worker, total_workers)
        requeue_or_error(batch, queue, results_by_id, "Worker crashed unexpectedly", &)
        return
      end

      needs_respawn = false
      reply.each_with_index do |raw, i|
        item = batch[i]
        next unless item

        mut_id, retries, = item
        mutation = @mutations_by_id[mut_id]
        status = raw[:status]

        if %i[poisoned transient_error].include?(status)
          needs_respawn = true
          if retries.positive?
            queue.unshift([mut_id, retries - 1, true])
          else
            res = MutationResult.new(
              mutation: mutation,
              status: :error,
              duration: raw[:duration].to_f,
              examples_run: raw[:examples_run].to_i,
              error_message: raw[:error_message]
            )
            results_by_id[mut_id] = res
            yield(res)
          end
        else
          res = MutationResult.new(
            mutation: mutation,
            status: status,
            duration: raw[:duration].to_f,
            killing_test: raw[:killing_test],
            examples_run: raw[:examples_run].to_i,
            error_message: raw[:error_message]
          )
          results_by_id[mut_id] = res
          yield(res)
        end
      end

      # Re-queue any remaining items from a batch truncated by poisoning
      if reply.length < batch.length
        batch[reply.length..].reverse_each do |mut_id, retries, _|
          queue.unshift([mut_id, retries, true])
        end
      end

      respawn_worker(worker, total_workers) if needs_respawn
    end

    def handle_worker_timeout(worker, queue, results_by_id, total_workers)
      batch = worker.current_batch
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - worker.started_at
      kill_process_group(worker.pid)
      respawn_worker(worker, total_workers)

      if batch.length > 1
        # Degrade batch into single items so only the true infinite-loop mutation times out.
        batch.reverse_each do |mut_id, retries, _|
          queue.unshift([mut_id, retries, true])
        end
      else
        mut_id = batch.first[0]
        mutation = @mutations_by_id[mut_id]
        res = MutationResult.new(
          mutation: mutation,
          status: :timeout,
          duration: elapsed,
          error_message: "Timed out after #{@timeout_sec.round(1)}s"
        )
        results_by_id[mut_id] = res
        yield(res)
      end
    end

    def requeue_or_error(batch, queue, results_by_id, msg)
      if batch.length > 1
        batch.reverse_each { |mut_id, retries, _| queue.unshift([mut_id, retries, true]) }
        return
      end

      mut_id, retries, = batch.first
      if retries.positive?
        queue.unshift([mut_id, retries - 1, true])
      else
        res = MutationResult.new(
          mutation: @mutations_by_id[mut_id],
          status: :error,
          error_message: msg
        )
        results_by_id[mut_id] = res
        yield(res)
      end
    end

    def spawn_worker(slot, total_workers)
      p_read, c_write = IO.pipe
      c_read, p_write = IO.pipe
      p_read.binmode
      c_write.binmode
      c_read.binmode
      p_write.binmode

      pid = Process.fork do
        # Close all pipes inherited from previously spawned sibling workers so EOF propagates immediately.
        @workers.each do |sibling|
          sibling.to_worker.close unless sibling.to_worker.closed?
          sibling.from_worker.close unless sibling.from_worker.closed?
        end
        p_read.close
        p_write.close
        Process.setpgrp
        unless @config.verbose?
          $stdout.reopen(File::NULL, "w")
          $stderr.reopen(File::NULL, "w")
        end
        DbIsolation.after_fork(
          worker_index: slot,
          total_workers: total_workers,
          plan: @db_plan
        )
        worker_loop(c_read, c_write)
      ensure
        c_read.close unless c_read.closed?
        c_write.close unless c_write.closed?
        exit!(0)
      end

      c_read.close
      c_write.close

      Worker.new(
        slot: slot,
        pid: pid,
        to_worker: p_write,
        from_worker: p_read,
        busy: false,
        current_batch: nil,
        started_at: nil
      )
    end

    def respawn_worker(worker, total_workers)
      close_worker(worker, kill: true)
      fresh = spawn_worker(worker.slot, total_workers)
      worker.pid = fresh.pid
      worker.to_worker = fresh.to_worker
      worker.from_worker = fresh.from_worker
      worker.busy = false
      worker.current_batch = nil
      worker.started_at = nil
    end

    def worker_loop(read_io, write_io)
      loop do
        ids = read_frame(read_io)
        break if ids.nil?

        batch_results = []
        ids.each do |mut_id|
          raw = execute_one_in_worker(mut_id)
          batch_results << raw
          # Stop processing the rest of the batch immediately if worker state is poisoned.
          break if %i[poisoned transient_error].include?(raw[:status])
        end

        write_frame(write_io, batch_results)
      end
    ensure
      @rspec_runner.teardown_context_hooks! if @rspec_runner.respond_to?(:teardown_context_hooks!)
    end

    def execute_one_in_worker(mut_id)
      mutation = @mutations_by_id[mut_id]
      spec_files = @spec_files_by_source[mutation.file_path] || []

      if @installed_schemata_ids[mut_id]
        begin
          $__hurui_m = mut_id
          @rspec_runner.run_mutation(mutation, spec_files: spec_files, schemata_active: true)
        ensure
          $__hurui_m = 0
        end
      elsif (fb = @schemata_plan.fallback_for(mut_id))
        begin
          $__hurui_m = 0
          applied = Schemata.apply_fallback(fb)
          unless applied
            return { status: :error, killing_test: nil, examples_run: 0, duration: 0.0,
                     error_message: "Could not resolve module #{fb.namespace} for fallback mutation" }
          end
          @rspec_runner.run_mutation(mutation, spec_files: spec_files, schemata_active: false, probe_on_kill: false)
        ensure
          Schemata.restore_fallback(fb)
        end
      else
        { status: :error, killing_test: nil, examples_run: 0, duration: 0.0,
          error_message: "Mutation #{mut_id} has neither Schemata nor fallback plan" }
      end
    rescue Exception => e # rubocop:disable Lint/RescueException
      { status: :error, killing_test: nil, examples_run: 0, duration: 0.0,
        error_message: "#{e.class}: #{e.message}" }
    end

    def shutdown_workers!
      # Close all pipes first so every worker receives EOF in parallel.
      pending_pids = []
      @workers.each do |w|
        begin
          w.to_worker.close unless w.to_worker.closed?
        rescue StandardError
          nil
        end
        begin
          w.from_worker.close unless w.from_worker.closed?
        rescue StandardError
          nil
        end
        pending_pids << w.pid if w.pid
      end
      @workers.clear

      reap_pids_parallel(pending_pids)
    end

    def reap_pids_parallel(pids)
      return if pids.empty?

      pending = pids.dup
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.3
      interval = 0.0005

      until pending.empty?
        pending.reject! do |pid|
          !Process.waitpid(pid, Process::WNOHANG).nil?
        rescue Errno::ECHILD
          true
        end
        break if pending.empty?
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep(interval)
        interval = [interval * 2, 0.005].min
      end

      pending.each { |pid| kill_process_group(pid) }
    end

    def close_worker(worker, kill:)
      worker.to_worker.close unless worker.to_worker.closed?
      worker.from_worker.close unless worker.from_worker.closed?

      if kill
        kill_process_group(worker.pid)
      else
        # Give worker a brief moment to exit cleanly on pipe EOF, then reap.
        reap_pid(worker.pid)
      end
    rescue StandardError
      nil
    end

    def kill_process_group(pid)
      return unless pid

      begin
        Process.kill("-TERM", pid)
      rescue StandardError
        nil
      end
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.15
      loop do
        res = Process.waitpid(pid, Process::WNOHANG)
        return if res
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep(0.01)
      end
      begin
        Process.kill("-KILL", pid)
      rescue StandardError
        nil
      end
      begin
        Process.waitpid(pid)
      rescue StandardError
        nil
      end
    rescue Errno::ECHILD, Errno::ESRCH
      nil
    end

    def reap_pid(pid)
      return unless pid

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.3
      loop do
        res = Process.waitpid(pid, Process::WNOHANG)
        return if res
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep(0.005)
      end
      kill_process_group(pid)
    rescue Errno::ECHILD
      nil
    end

    def write_frame(io, obj)
      data = Marshal.dump(obj)
      io.write([data.bytesize].pack("N"))
      io.write(data)
      io.flush
    end

    def read_frame(io)
      header = io.read(4)
      return nil if header.nil? || header.bytesize < 4

      len = header.unpack1("N")
      payload = io.read(len)
      return nil if payload.nil? || payload.bytesize < len

      Marshal.load(payload) # rubocop:disable Security/MarshalLoad
    end
  end
end
