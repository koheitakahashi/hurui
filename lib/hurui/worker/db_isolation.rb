# frozen_string_literal: true

require "erb"
require "securerandom"
require "yaml"
require_relative "db_isolation/adapters/sqlite"
require_relative "db_isolation/adapters/postgresql"
require_relative "db_isolation/adapters/mysql"
require_relative "db_isolation/cleanup_registry"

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
        SQLite3::BusyException
        SQLite3::LockedException
        Mysql2::Error::ConnectionError
        Mysql2::Error::TimeoutError
        Trilogy::ConnectionError
        Trilogy::ConnectionClosedError
        Trilogy::TimeoutError
      ].freeze

      WorkerPlan = Data.define(:adapter_kind, :base_config, :slot_configs, :cloned_databases, :sqlite_files, :uses_test_env_number)

      module_function

      def active_record_loaded?
        defined?(::ActiveRecord::Base) && ::ActiveRecord::Base.respond_to?(:connection_handler)
      end

      def transient_error?(exception)
        return false unless exception

        klass = exception.class
        while klass && klass != Object
          return true if TRANSIENT_ERROR_CLASS_NAMES.include?(klass.name)

          klass = klass.superclass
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

        return build_test_env_plan(kind, cfg, worker_count, root: root) if database_yml_uses_test_env_number?(root: root)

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
            ::ActiveRecord::Base.establish_connection(slot_cfg)
          rescue StandardError => error
            logger&.warn("Worker #{worker_index} failed to connect to isolated DB (#{error.class}: #{error.message})")
            raise
          end
        end

        return unless plan&.adapter_kind == :sqlite

        Adapters::Sqlite.apply_worker_pragmas(isolated_clone: !plan.uses_test_env_number, logger: logger)
      end

      def cleanup(plan, config: nil, stderr: $stderr, logger: nil)
        return unless plan

        CleanupRegistry.unregister(plan)
        log = logger || Support::Logger.new(io: stderr, debug: config&.debug? || false, quiet: config&.quiet? || false)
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

      def database_yml_path(root: nil)
        candidates = []
        candidates << File.join(root.to_s, "config", "database.yml") if root && !root.to_s.empty?
        candidates << File.join(::Rails.root.to_s, "config", "database.yml") if defined?(::Rails) && ::Rails.respond_to?(:root) && ::Rails.root
        candidates << File.join("config", "database.yml")
        candidates.uniq.find { |path| File.exist?(path) }
      rescue StandardError
        nil
      end

      def database_yml_uses_test_env_number?(root: nil)
        path = database_yml_path(root: root)
        return false unless path

        File.read(path).include?("TEST_ENV_NUMBER")
      rescue StandardError
        false
      end

      def resolve_test_env_config(slot, fallback_cfg, root: nil)
        path = database_yml_path(root: root)
        return fallback_cfg unless path

        prev = ENV.fetch("TEST_ENV_NUMBER", nil)
        begin
          ENV["TEST_ENV_NUMBER"] = slot.zero? ? "" : (slot + 1).to_s
          rendered = ERB.new(File.read(path)).result
          parsed = YAML.safe_load(rendered, aliases: true) || {}
          env_cfg = parsed[ENV["RAILS_ENV"] || "test"]
          return fallback_cfg unless env_cfg.is_a?(Hash)

          target = env_cfg.key?("adapter") ? env_cfg : env_cfg.values.find { |val| val.is_a?(Hash) && val.key?("adapter") }
          return fallback_cfg unless target

          resolved = target.transform_keys(&:to_sym)
          resolve_sqlite_test_env_path(resolved, root: root)
        ensure
          prev.nil? ? ENV.delete("TEST_ENV_NUMBER") : ENV["TEST_ENV_NUMBER"] = prev
        end
      rescue StandardError
        fallback_cfg
      end

      def resolve_sqlite_test_env_path(db_cfg, root: nil)
        return db_cfg unless root && !root.to_s.empty? && classify_adapter(db_cfg[:adapter]) == :sqlite

        db_path = db_cfg[:database].to_s
        return db_cfg if db_path.empty? || db_path == ":memory:" || File.absolute_path?(db_path)

        db_cfg.merge(database: File.expand_path(Support::PathUtils.resolve_in_root(db_path, root: root)))
      end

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

      def truncate_db_name(name, max_len)
        return name if name.length <= max_len

        suffix = name[-16..]
        prefix = name[0...(max_len - suffix.length)]
        "#{prefix}#{suffix}"
      end

      def build_test_env_plan(kind, cfg, worker_count, root: nil)
        slot_configs = {}
        worker_count.times { |slot| slot_configs[slot] = resolve_test_env_config(slot, cfg, root: root) }
        WorkerPlan.new(
          adapter_kind: kind,
          base_config: cfg,
          slot_configs: slot_configs,
          cloned_databases: [],
          sqlite_files: [],
          uses_test_env_number: true
        )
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
