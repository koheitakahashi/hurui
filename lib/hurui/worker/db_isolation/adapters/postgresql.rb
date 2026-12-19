# frozen_string_literal: true

module Hurui
  module Worker
    module DbIsolation
      module Adapters
        # PostgreSQL per-worker database isolation via `CREATE DATABASE ... WITH TEMPLATE ...`.
        #
        # @api private
        module Postgresql
          module_function

          def prepare(cfg, worker_count, token, maintenance_db: "postgres", logger: nil)
            source_db = cfg[:database].to_s
            return nil if source_db.empty?

            slot_configs = {}
            cloned = []
            completed = false
            DbIsolation.before_fork(logger: logger)

            begin
              conn = connect_maintenance_db(cfg, maintenance_db)
              terminate_backends(conn, source_db, logger: logger)

              worker_count.times do |slot|
                clone_db = DbIsolation.truncate_db_name("#{source_db}_h_#{token}_w#{slot}", 63)
                cloned << clone_db
                conn.execute(%(DROP DATABASE IF EXISTS "#{ident(clone_db)}"))
                conn.execute(%(CREATE DATABASE "#{ident(clone_db)}" WITH TEMPLATE "#{ident(source_db)}"))
                slot_configs[slot] = cfg.merge(database: clone_db)
              end
              completed = true
            rescue StandardError => error
              logger&.warn("PostgreSQL worker DB cloning skipped (#{error.message}); falling back to shared DB.")
              return nil
            ensure
              cleanup_partial(cfg, cloned, maintenance_db: maintenance_db, logger: logger) unless completed
              DbIsolation.before_fork(logger: logger)
              begin
                ::ActiveRecord::Base.establish_connection(cfg)
              rescue StandardError
                nil
              end
            end

            WorkerPlan.new(
              adapter_kind: :postgresql,
              base_config: cfg,
              slot_configs: slot_configs,
              cloned_databases: cloned,
              sqlite_files: [],
              uses_test_env_number: false
            )
          end

          def cleanup_partial(cfg, cloned, maintenance_db: "postgres", logger: nil)
            return if cloned.empty?

            partial = WorkerPlan.new(
              adapter_kind: :postgresql, base_config: cfg, slot_configs: {},
              cloned_databases: cloned, sqlite_files: [], uses_test_env_number: false
            )
            cleanup(partial, maintenance_db: maintenance_db, logger: logger)
          end

          def cleanup(plan, maintenance_db: "postgres", logger: nil)
            return if plan.cloned_databases.empty?

            DbIsolation.before_fork(logger: logger)
            connect_maintenance_db(plan.base_config, maintenance_db)

            DbIsolation.run_with_pool_parallelism(plan.cloned_databases) do |conn, clone_db|
              drop_database(conn, clone_db, logger: logger)
            end
          rescue StandardError => error
            logger&.warn("Failed to drop PostgreSQL worker DBs: #{error.message}")
          ensure
            DbIsolation.before_fork(logger: logger)
            begin
              ::ActiveRecord::Base.establish_connection(plan.base_config)
            rescue StandardError
              nil
            end
          end

          def connect_maintenance_db(cfg, maintenance_db)
            candidates = [maintenance_db, "template1"].compact.reject(&:empty?).uniq
            last_error = nil
            candidates.each do |db|
              maint_cfg = maintenance_db_config(cfg, db)
              ::ActiveRecord::Base.establish_connection(maint_cfg)
              conn = ::ActiveRecord::Base.connection
              conn.execute("SELECT 1")
              disable_maintenance_timeouts(conn)
              return conn
            rescue StandardError => error
              last_error = error
            end
            raise last_error
          end

          def maintenance_db_config(cfg, db)
            maint_cfg = cfg.merge(database: db, schema_search_path: nil)
            if maint_cfg[:variables].is_a?(Hash)
              cleaned = maint_cfg[:variables].reject { |key, _| %w[statement_timeout lock_timeout].include?(key.to_s.downcase) }
              maint_cfg[:variables] = cleaned.merge("statement_timeout" => 0, "lock_timeout" => 0)
            end
            maint_cfg
          end

          def disable_maintenance_timeouts(conn)
            conn.execute("SET statement_timeout = 0")
            conn.execute("SET lock_timeout = 0")
          rescue StandardError
            nil
          end

          def drop_database(conn, clone_db, logger: nil)
            conn.execute(%(DROP DATABASE IF EXISTS "#{ident(clone_db)}" WITH (FORCE)))
          rescue StandardError
            terminate_backends(conn, clone_db, logger: logger)
            conn.execute(%(DROP DATABASE IF EXISTS "#{ident(clone_db)}"))
          end

          def terminate_backends(conn, db_name, logger: nil)
            quoted = conn.quote(db_name)
            conn.execute(<<~SQL)
              SELECT pg_terminate_backend(pid)
              FROM pg_stat_activity
              WHERE datname = #{quoted} AND pid <> pg_backend_pid()
            SQL
          rescue StandardError => error
            logger&.debug("pg_terminate_backend skipped for #{db_name}: #{error.class}: #{error.message}")
            nil
          end

          def ident(name)
            name.to_s.gsub('"', '""')
          end
        end
      end
    end
  end
end
