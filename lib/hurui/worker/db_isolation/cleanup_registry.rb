# frozen_string_literal: true

module Hurui
  module Worker
    module DbIsolation
      # Tracks active worker database plans so abnormal exits still attempt cleanup
      # in the owning parent process.
      #
      # @api private
      module CleanupRegistry
        MUTEX = Mutex.new

        module_function

        def active_plans
          @active_plans ||= {}.compare_by_identity
        end

        def register(plan, config: nil, logger: nil)
          return unless plan

          owner_pid = Process.pid
          MUTEX.synchronize do
            active_plans[plan] = [config, logger, owner_pid]
            install_at_exit_hook!
          end
        end

        def unregister(plan)
          return unless plan

          MUTEX.synchronize { active_plans.delete(plan) }
        end

        def install_at_exit_hook!
          return if @at_exit_hook_installed

          @at_exit_hook_installed = true
          at_exit { cleanup_registered_plans! }
        end

        def cleanup_registered_plans!(current_pid: Process.pid)
          entries = MUTEX.synchronize { active_plans.to_a }
          entries.each do |plan, (cfg, log, owner_pid)|
            next unless current_pid == owner_pid

            begin
              DbIsolation.cleanup(plan, config: cfg, logger: log)
            rescue StandardError
              nil
            end
          end
        end
      end
    end
  end
end
