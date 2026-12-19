# frozen_string_literal: true

require "etc"

module Hurui
  module Support
    # Platform capability checks and process-group lifecycle helpers shared across runner and worker pool.
    #
    # @api private
    module Platform
      module_function

      def default_jobs
        if RUBY_PLATFORM.include?("darwin")
          p_cores = darwin_perf_cores
          return [p_cores, 1].max if p_cores&.positive?
        end

        [Etc.nprocessors, 1].max
      end

      def darwin_perf_cores
        return @darwin_perf_cores if defined?(@darwin_perf_cores)

        @darwin_perf_cores = begin
          out = IO.popen(["/usr/sbin/sysctl", "-n", "hw.perflevel0.physicalcpu"], err: File::NULL, &:read)
          Integer(out.to_s.strip, exception: false)
        rescue StandardError
          nil
        end
      end

      def ensure_fork_supported!
        return if Process.respond_to?(:fork)

        raise UnsupportedPlatformError,
              "Hurui requires POSIX Process.fork (Linux/macOS); current platform (#{RUBY_PLATFORM}) is not supported."
      end

      def wait_for_exit(pid, timeout:)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        interval = 0.001
        loop do
          return true if Process.waitpid(pid, Process::WNOHANG)
          return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          sleep(interval)
          interval = [interval * 2, 0.01].min
        end
      rescue Errno::ECHILD
        true
      end

      def kill_process_group(pid, grace: 0.2)
        return unless pid

        signal_group("-TERM", pid)
        return if wait_for_exit(pid, timeout: grace)

        signal_group("-KILL", pid)
        begin
          Process.waitpid(pid)
        rescue StandardError
          nil
        end
      rescue Errno::ECHILD, Errno::ESRCH
        nil
      end

      def signal_group(sig, pid)
        Process.kill(sig, pid)
      rescue StandardError
        nil
      end
    end
  end
end
