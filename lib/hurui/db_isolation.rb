# frozen_string_literal: true

require "fileutils"

module Hurui
  # Handles fork-safe ActiveRecord connection pooling and per-worker SQLite database
  # isolation when running multi-core Zygote workers against a Rails application.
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

    module_function

    def active_record_loaded?
      defined?(::ActiveRecord::Base) && ::ActiveRecord::Base.respond_to?(:connection_handler)
    end

    # Disconnect all inherited pools in the parent BEFORE forking so child workers
    # never share live database sockets or file descriptors.
    def before_fork
      return unless active_record_loaded?

      handler = ::ActiveRecord::Base.connection_handler
      if handler.respond_to?(:clear_all_connections!)
        begin
          handler.clear_all_connections!(:all)
        rescue ArgumentError
          handler.clear_all_connections!
        end
      end
      if handler.respond_to?(:connection_pool_list)
        begin
          pools = handler.connection_pool_list(:all)
        rescue ArgumentError
          pools = handler.connection_pool_list
        end
        pools.each { |pool| pool.disconnect! if pool.respond_to?(:disconnect!) }
      end
    rescue StandardError
      nil
    end

    # Re-establish clean connections inside a forked worker process.
    # For SQLite databases, copies the DB file per worker when `copy_worker_databases` is enabled.
    def after_fork(worker_index:, total_workers:, copy_worker_databases: true)
      return unless active_record_loaded?

      if total_workers > 1 && !ENV.key?("TEST_ENV_NUMBER")
        ENV["TEST_ENV_NUMBER"] = worker_index == 0 ? "" : (worker_index + 1).to_s
      end

      discard_inherited_pools

      if copy_worker_databases && worker_index > 0 && sqlite_adapter?
        setup_sqlite_worker_copy(worker_index)
      else
        ::ActiveRecord::Base.establish_connection
      end
    rescue StandardError
      nil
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

    def discard_inherited_pools
      handler = ::ActiveRecord::Base.connection_handler
      return unless handler.respond_to?(:connection_pool_list)

      pools = begin
                handler.connection_pool_list(:all)
              rescue ArgumentError
                handler.connection_pool_list
              end
      pools.each { |pool| pool.discard! if pool.respond_to?(:discard!) }
    rescue StandardError
      nil
    end

    def sqlite_adapter?
      cfg = current_db_config
      return false unless cfg

      adapter = cfg[:adapter].to_s
      adapter.include?("sqlite")
    rescue StandardError
      false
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

    def setup_sqlite_worker_copy(worker_index)
      cfg = current_db_config
      return ::ActiveRecord::Base.establish_connection unless cfg

      db_path = cfg[:database].to_s
      if db_path.empty? || db_path == ":memory:" || !File.exist?(db_path)
        return ::ActiveRecord::Base.establish_connection
      end

      tmp_dir = File.join("tmp", "hurui_db")
      FileUtils.mkdir_p(tmp_dir)
      worker_db = File.join(tmp_dir, "worker_#{Process.pid}_#{worker_index}.sqlite3")
      FileUtils.cp(db_path, worker_db)

      at_exit do
        FileUtils.rm_f(worker_db)
        FileUtils.rm_f("#{worker_db}-wal")
        FileUtils.rm_f("#{worker_db}-shm")
      end

      ::ActiveRecord::Base.establish_connection(cfg.merge(database: worker_db))
    end
  end
end
