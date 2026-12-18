# frozen_string_literal: true

module Hurui
  class WorkerPool
    # OS process-group lifecycle helpers (shutdown, parallel reaping, SIGTERM -> SIGKILL).
    #
    # @api private
    module ProcessControl
      private

      def ensure_fork_supported!
        return if Process.respond_to?(:fork)

        raise UnsupportedPlatformError,
              "Hurui requires POSIX Process.fork (Linux/macOS); current platform (#{RUBY_PLATFORM}) is not supported."
      end

      def close_inherited_pipes(p_read, p_write)
        @workers.each do |sibling|
          sibling.to_worker.close unless sibling.to_worker.closed?
          sibling.from_worker.close unless sibling.from_worker.closed?
        end
        p_read.close
        p_write.close
      end

      def silence_worker_stdio!
        $stdout.reopen(File::NULL, "w")
        $stderr.reopen(File::NULL, "w")
      end

      def shutdown_workers!
        pending_pids = []
        @workers.each do |worker|
          begin
            worker.to_worker.close unless worker.to_worker.closed?
          rescue StandardError
            nil
          end
          begin
            worker.from_worker.close unless worker.from_worker.closed?
          rescue StandardError
            nil
          end
          pending_pids << worker.pid if worker.pid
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
          break if pending.empty? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          sleep(interval)
          interval = [interval * 2, 0.005].min
        end

        pending.each { |pid| kill_process_group(pid) }
      end

      def close_and_kill_worker(worker)
        worker.to_worker.close unless worker.to_worker.closed?
        worker.from_worker.close unless worker.from_worker.closed?
        kill_process_group(worker.pid)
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
          return if Process.waitpid(pid, Process::WNOHANG)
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
    end
  end
end
