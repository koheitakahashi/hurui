# frozen_string_literal: true

require "securerandom"
require_relative "db_isolation/adapters/sqlite"
require_relative "db_isolation/adapters/postgresql"
require_relative "db_isolation/adapters/mysql"
require_relative "db_isolation/cleanup_registry"
require_relative "db_isolation/test_env_config"

module Hurui
  module Worker
    # First-class multi-worker database isolation for Rails / ActiveRecord across
    # SQLite, PostgreSQL, and MySQL (`mysql2` / `trilogy`).
    #
    # @api private
    module DbIsolation
      TRANSIENT_ERROR_CLASS_NAMES = %w[
        ActiveRecord::Deadlocked
        ActiveRecord::LockWaitTimeout
        ActiveRecord::StatementTimeout
        ActiveRecord::ConnectionNotEstablished
        ActiveRecord::ConnectionFailed
        ActiveRecord::AdapterTimeout
        SQLite3::BusyException
        SQLite3::LockedException
        Mysql2::Error::ConnectionError
        Mysql2::Error::TimeoutError
        Trilogy::ConnectionError
        Trilogy::BaseConnectionError
        Trilogy::ConnectionClosed
        Trilogy::TimeoutError
      ].freeze

      MAX_CAUSE_DEPTH = 10

      WorkerPlan = Data.define(:adapter_kind, :base_config, :slot_configs, :cloned_databases, :sqlite_files, :uses_test_env_number)

      module_function

      def active_record_loaded?
        defined?(::ActiveRecord::Base) && ::ActiveRecord::Base.respond_to?(:connection_handler)
      end

      def transient_error?(exception)
        current = exception
        depth = 0
        while current && depth < MAX_CAUSE_DEPTH
          return true if current.class.ancestors.any? { |mod| TRANSIENT_ERROR_CLASS_NAMES.include?(mod.name) }

          next_cause = current.respond_to?(:cause) ? current.cause : nil
          break if next_cause.nil? || next_cause.equal?(current)

          current = next_cause
          depth += 1
        end
        false
      end

      def prepare_workers(worker_count:, copy_worker_databases: true, config: nil, stderr: $stderr, logger: nil)
        return nil unless active_record_loaded?
        return nil if worker_count <= 1

        cfg = current_db_config
        return nil unless cfg

        kind = classify_adapter(cfg[:adapter])
        return nil unless kind

        log = logger || Support::Logger.new(io: stderr, debug: config&.debug? || false, quiet: config&.quiet? || false)
        warn_if_multiple_databases!(log)
        root = config&.root

        if database_yml_uses_test_env_number?(root: root)
          test_env_plan = build_test_env_plan(kind, cfg, worker_count, root: root)
          missing = TestEnvConfig.missing_worker_databases(kind, test_env_plan.slot_configs, base_database: cfg[:database], root: root)
          return test_env_plan if missing.empty?

          if copy_worker_databases
            log.debug("TEST_ENV_NUMBER worker databases not found (#{missing.join(", ")}); cloning from #{cfg[:database]} instead.")
          else
            log.warn("TEST_ENV_NUMBER worker databases not found (#{missing.join(", ")}); workers may fail to connect.")
            return test_env_plan
          end
        end

        return nil unless copy_worker_databases

        plan = prepare_adapter_plan(kind, cfg, worker_count, config, log)
        CleanupRegistry.register(plan, config: config, logger: log) if plan
        plan
      end

      def prepare_adapter_plan(kind, cfg, worker_count, config, log)
        db_cfg = config&.database
        token = SecureRandom.hex(4)
        case kind
        when :sqlite
          Adapters::Sqlite.prepare(cfg, worker_count, token, tmp_dir: db_cfg&.sqlite_tmp_dir, root: config&.root, logger: log)
        when :postgresql
          Adapters::Postgresql.prepare(cfg, worker_count, token, maintenance_db: db_cfg&.pg_maintenance_db || "postgres", logger: log)
        when :mysql
          Adapters::Mysql.prepare(cfg, worker_count, token, logger: log)
        end
      end

      def before_fork(logger: nil)
        return unless active_record_loaded?

        handler = ::ActiveRecord::Base.connection_handler
        if handler.respond_to?(:clear_all_connections!)
          begin
            handler.clear_all_connections!(:all)
          rescue ArgumentError
            handler.clear_all_connections!
          end
        end
        each_pool(handler) { |pool| pool.disconnect! if pool.respond_to?(:disconnect!) }
      rescue StandardError => error
        logger&.debug("DbIsolation.before_fork failed: #{error.class}: #{error.message}")
        nil
      end

      def after_fork(worker_index:, total_workers:, plan: nil, logger: nil)
        return unless active_record_loaded?

        if total_workers > 1 && (!ENV.key?("TEST_ENV_NUMBER") || plan&.uses_test_env_number)
          ENV["TEST_ENV_NUMBER"] = worker_index.zero? ? "" : (worker_index + 1).to_s
        end

        slot_cfg = plan&.slot_configs&.[](worker_index)
        if slot_cfg
          begin
            reestablish_worker_connections!(slot_cfg, plan: plan, worker_index: worker_index, logger: logger)
          rescue StandardError => error
            logger&.warn("Worker #{worker_index} failed to connect to isolated DB (#{error.class}: #{error.message})")
            raise
          end
        end

        return unless plan&.adapter_kind == :sqlite

        Adapters::Sqlite.apply_worker_pragmas(isolated_clone: !plan.uses_test_env_number, logger: logger)
      end

      def reestablish_worker_connections!(slot_cfg, plan:, worker_index:, logger: nil)
        ::ActiveRecord::Base.establish_connection(slot_cfg)
        base_db = plan&.base_config&.[](:database)
        slot_db = slot_cfg[:database]
        return unless base_db && slot_db && base_db != slot_db

        handler = ::ActiveRecord::Base.connection_handler
        return unless handler.respond_to?(:establish_connection)

        reestablish_matching_pools!(handler, base_db: base_db, slot_cfg: slot_cfg, worker_index: worker_index, logger: logger)
      end

      def reestablish_matching_pools!(handler, base_db:, slot_cfg:, worker_index:, logger: nil)
        each_pool(handler) do |pool|
          next unless pool.respond_to?(:db_config) && pool.respond_to?(:pool_config)

          db_cfg = pool.db_config
          next unless db_cfg && db_cfg.database == base_db

          owner = pool_owner_name(pool.pool_config)
          next unless owner

          pool_hash = db_cfg.respond_to?(:configuration_hash) ? db_cfg.configuration_hash : {}
          merged = pool_hash.merge(database: slot_cfg[:database])
          handler.establish_connection(merged, owner_name: owner, role: pool.role, shard: pool.shard)
        rescue StandardError => error
          logger&.debug("Worker #{worker_index} skipped secondary pool #{owner}: #{error.class}: #{error.message}")
        end
      end

      def pool_owner_name(pool_config)
        return nil unless pool_config

        if pool_config.respond_to?(:connection_descriptor) && pool_config.connection_descriptor
          pool_config.connection_descriptor.name
        elsif pool_config.respond_to?(:connection_class)
          owner = pool_config.connection_class
          owner.is_a?(Module) ? owner.name : owner
        end
      end

      def cleanup(plan, config: nil, stderr: $stderr, logger: nil)
        return unless plan

        log = logger || Support::Logger.new(io: stderr, debug: config&.debug? || false, quiet: config&.quiet? || false)
        begin
          case plan.adapter_kind
          when :sqlite
            Adapters::Sqlite.cleanup(plan)
          when :postgresql
            Adapters::Postgresql.cleanup(plan, maintenance_db: config&.database&.pg_maintenance_db || "postgres", logger: log)
          when :mysql
            Adapters::Mysql.cleanup(plan, logger: log)
          end
        rescue StandardError => error
          log&.warn("Failed to clean up worker databases: #{error.message}")
        ensure
          CleanupRegistry.unregister(plan)
        end
      end

      def classify_adapter(adapter)
        name = adapter.to_s.downcase
        return :sqlite if name.include?("sqlite")
        return :postgresql if name.include?("postgres") || name.include?("postgis")
        return :mysql if name.include?("mysql") || name.include?("trilogy")

        nil
      end

      def current_db_config
        if ::ActiveRecord::Base.respond_to?(:connection_db_config)
          ::ActiveRecord::Base.connection_db_config.configuration_hash
        elsif ::ActiveRecord::Base.respond_to?(:connection_config)
          ::ActiveRecord::Base.connection_config
        end
      rescue StandardError
        nil
      end

      def warn_if_multiple_databases!(logger)
        handler = ::ActiveRecord::Base.connection_handler
        dbs = []
        each_pool(handler) do |pool|
          db_name = pool.respond_to?(:db_config) ? pool.db_config&.database : nil
          dbs << db_name if db_name
        end
        return if dbs.uniq.length <= 1

        logger&.warn(
          "Multiple ActiveRecord databases detected (#{dbs.uniq.join(", ")}); " \
          "Hurui automatically clones only the primary database. Use TEST_ENV_NUMBER in database.yml for full multi-DB isolation."
        )
      rescue StandardError
        nil
      end

      def each_pool(handler, &)
        return unless handler.respond_to?(:connection_pool_list)

        pools = begin
          handler.connection_pool_list(:all)
        rescue ArgumentError
          handler.connection_pool_list
        end
        pools.each(&)
      end

      def database_yml_path(root: nil) = TestEnvConfig.database_yml_path(root: root)
      def database_yml_uses_test_env_number?(root: nil) = TestEnvConfig.uses_test_env_number?(root: root)
      def resolve_test_env_config(slot, fallback_cfg, root: nil) = TestEnvConfig.resolve(slot, fallback_cfg, root: root)
      def resolve_sqlite_test_env_path(db_cfg, root: nil) = TestEnvConfig.resolve_sqlite_path(db_cfg, root: root)

      def run_with_pool_parallelism(items, max_threads: 4, &block)
        return if items.empty?

        pool = ::ActiveRecord::Base.respond_to?(:connection_pool) ? ::ActiveRecord::Base.connection_pool : nil
        pool_size = pool.respond_to?(:size) ? pool.size.to_i : 1
        concurrency = [items.length, pool_size - 1, max_threads].min

        if concurrency <= 1 || !pool.respond_to?(:with_connection)
          conn = ::ActiveRecord::Base.connection
          items.each { |item| block.call(conn, item) }
          return
        end

        execute_pool_threads(pool, items, concurrency, &block)
      end

      def truncate_db_name(name, max_bytes)
        return name if name.bytesize <= max_bytes

        suffix = name[-16..] || name
        budget = [max_bytes - suffix.bytesize, 0].max
        prefix = +""
        name.each_char do |char|
          break if prefix.bytesize + char.bytesize > budget

          prefix << char
        end
        "#{prefix}#{suffix}"
      end

      def build_test_env_plan(kind, cfg, worker_count, root: nil)
        TestEnvConfig.build_plan(kind, cfg, worker_count, root: root)
      end

      def execute_pool_threads(pool, items, concurrency, &block)
        work_queue = Queue.new
        items.each { |item| work_queue << item }

        first_error = nil
        err_mutex = Mutex.new
        threads = concurrency.times.map do
          Thread.new do
            pool.with_connection do |conn|
              loop do
                item = begin
                  work_queue.pop(true)
                rescue StandardError
                  break
                end
                break if err_mutex.synchronize { !first_error.nil? }

                block.call(conn, item)
              end
            end
          rescue StandardError => error
            err_mutex.synchronize { first_error ||= error }
          end
        end
        threads.each(&:join)
        raise first_error if first_error
      end
    end
  end
end
