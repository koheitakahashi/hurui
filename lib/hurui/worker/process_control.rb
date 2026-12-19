# frozen_string_literal: true

module Hurui
  module Worker
    # OS process-group lifecycle helpers (shutdown, parallel reaping, SIGTERM -> SIGKILL).
    #
    # @api private
    module ProcessControl
      private

      def ensure_fork_supported!
        Support::Platform.ensure_fork_supported!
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
      ensure
        begin
          kill_process_group(worker.pid)
        rescue StandardError
          nil
        end
      end

      def kill_process_group(pid)
        Support::Platform.kill_process_group(pid, grace: 0.15)
      end
    end
  end
end
