# frozen_string_literal: true

require "erb"
require "fileutils"
require "securerandom"
require "yaml"

module Hurui
  # First-class multi-worker database isolation for Rails / ActiveRecord across
  # SQLite, PostgreSQL, and MySQL (mysql2 / trilogy).
  #
  # Lifecycle (managed by WorkerPool in the parent process so even SIGKILL'd workers
  # never leak temporary databases):
  #   1. `plan = DbIsolation.prepare_workers(worker_count:, copy_worker_databases:)`
  #      - Detects whether `config/database.yml` already uses `TEST_ENV_NUMBER` (parallel_tests style)
  #      - Otherwise clones per-worker databases (slots 1..N-1) for SQLite, PostgreSQL, or MySQL
  #   2. `DbIsolation.before_fork` — disconnects all ActiveRecord pools in the parent
  #   3. `DbIsolation.after_fork(worker_index:, plan:)` — discards inherited pools and connects
  #      each worker slot to its isolated database
  #   4. `DbIsolation.cleanup(plan)` (in parent `ensure`) — drops all cloned DBs / temp files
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

    # Prepares per-worker database configs in the parent BEFORE forking.
    # Returns a WorkerPlan (or nil if ActiveRecord is not loaded or worker_count <= 1).
    def prepare_workers(worker_count:, copy_worker_databases: true, stderr: $stderr)
      return nil unless active_record_loaded?
      return nil if worker_count <= 1

      cfg = current_db_config
      return nil unless cfg

      kind = classify_adapter(cfg[:adapter])
      return nil unless kind

      # Case 1: config/database.yml already interpolates TEST_ENV_NUMBER (e.g. parallel_tests)
      if database_yml_uses_test_env_number?
        slot_configs = {}
        worker_count.times do |slot|
          slot_configs[slot] = resolve_test_env_config(slot, cfg)
        end
        return WorkerPlan.new(
          adapter_kind: kind,
          base_config: cfg,
          slot_configs: slot_configs,
          cloned_databases: [],
          sqlite_files: [],
          uses_test_env_number: true
        )
      end

      return nil unless copy_worker_databases

      # Case 2: Clone per-worker databases for slots 1..(worker_count - 1) (slot 0 uses original DB)
      token = SecureRandom.hex(4)
      case kind
      when :sqlite
        prepare_sqlite_clones(cfg, worker_count, token)
      when :postgresql
        prepare_postgresql_clones(cfg, worker_count, token, stderr: stderr)
      when :mysql
        prepare_mysql_clones(cfg, worker_count, token, stderr: stderr)
      end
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
      each_pool(handler) { |pool| pool.disconnect! if pool.respond_to?(:disconnect!) }
    rescue StandardError
      nil
    end

    # Re-establish clean connections inside a forked worker process.
    # Because `before_fork` already disconnected every socket cleanly, pools on the
    # same DB reconnect lazily on first query; workers assigned a cloned DB replace
    # the connection config explicitly via `establish_connection`.
    def after_fork(worker_index:, total_workers:, plan: nil)
      return unless active_record_loaded?

      if total_workers > 1 && (!ENV.key?("TEST_ENV_NUMBER") || plan&.uses_test_env_number)
        ENV["TEST_ENV_NUMBER"] = worker_index.zero? ? "" : (worker_index + 1).to_s
      end

      slot_cfg = plan&.slot_configs&.[](worker_index)
      ::ActiveRecord::Base.establish_connection(slot_cfg) if slot_cfg

      apply_sqlite_worker_pragmas(isolated_clone: worker_index.positive? && !plan.uses_test_env_number) if plan&.adapter_kind == :sqlite
    rescue StandardError
      nil
    end

    # Applies safe performance PRAGMAs to worker SQLite connections.
    # Session-local PRAGMAs (`synchronous`, `temp_store`) never persist to disk;
    # `journal_mode = MEMORY` is applied only to ephemeral cloned worker databases.
    def apply_sqlite_worker_pragmas(isolated_clone: false)
      conn = ::ActiveRecord::Base.connection
      conn.execute("PRAGMA synchronous = OFF")
      conn.execute("PRAGMA temp_store = MEMORY")
      conn.execute("PRAGMA journal_mode = MEMORY") if isolated_clone
    rescue StandardError
      nil
    end

    # Cleans up any temporary databases or SQLite files created by `prepare_workers`.
    def cleanup(plan, stderr: $stderr)
      return unless plan

      case plan.adapter_kind
      when :sqlite
        plan.sqlite_files.each do |path|
          FileUtils.rm_f(path)
          FileUtils.rm_f("#{path}-wal")
          FileUtils.rm_f("#{path}-shm")
        end
      when :postgresql
        cleanup_postgresql_clones(plan, stderr: stderr)
      when :mysql
        cleanup_mysql_clones(plan, stderr: stderr)
      end
    rescue StandardError => e
      stderr&.puts "[hurui] Warning: failed to clean up worker databases: #{e.message}"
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

    def discard_inherited_pools
      handler = ::ActiveRecord::Base.connection_handler
      each_pool(handler) { |pool| pool.discard! if pool.respond_to?(:discard!) }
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

    def database_yml_path
      candidates = []
      candidates << File.join(::Rails.root.to_s, "config", "database.yml") if defined?(::Rails) && ::Rails.respond_to?(:root) && ::Rails.root
      candidates << File.join("config", "database.yml")
      candidates.uniq.find { |p| File.exist?(p) }
    rescue StandardError
      nil
    end

    def database_yml_uses_test_env_number?
      path = database_yml_path
      return false unless path

      File.read(path).include?("TEST_ENV_NUMBER")
    rescue StandardError
      false
    end

    def resolve_test_env_config(slot, fallback_cfg)
      path = database_yml_path
      return fallback_cfg unless path

      prev = ENV.fetch("TEST_ENV_NUMBER", nil)
      begin
        ENV["TEST_ENV_NUMBER"] = slot.zero? ? "" : (slot + 1).to_s
        rendered = ERB.new(File.read(path)).result
        parsed = YAML.safe_load(rendered, aliases: true) || {}
        env_name = ENV["RAILS_ENV"] || "test"
        env_cfg = parsed[env_name]
        return fallback_cfg unless env_cfg.is_a?(Hash)

        # Handle Rails multi-DB nested configs (e.g. test: { primary: { ... } })
        target = env_cfg.key?("adapter") ? env_cfg : env_cfg.values.find { |v| v.is_a?(Hash) && v.key?("adapter") }
        return fallback_cfg unless target

        target.transform_keys(&:to_sym)
      ensure
        prev.nil? ? ENV.delete("TEST_ENV_NUMBER") : ENV["TEST_ENV_NUMBER"] = prev
      end
    rescue StandardError
      fallback_cfg
    end

    # ── SQLite ────────────────────────────────────────────────────────────────
    def resolve_sqlite_path(db_path)
      raw = db_path.to_s
      return nil if raw.empty? || raw == ":memory:"
      return raw if File.absolute_path?(raw) && File.exist?(raw)

      if defined?(::Rails) && ::Rails.respond_to?(:root) && ::Rails.root
        rails_candidate = File.expand_path(raw, ::Rails.root.to_s)
        return rails_candidate if File.exist?(rails_candidate)
      end

      cwd_candidate = File.expand_path(raw)
      return cwd_candidate if File.exist?(cwd_candidate)

      nil
    end

    def prepare_sqlite_clones(cfg, worker_count, token)
      db_path = resolve_sqlite_path(cfg[:database])
      return nil unless db_path

      # Flush any WAL frames into the main DB file and release connections before copying
      # so cloned worker databases are consistent snapshots with no open handles.
      begin
        ::ActiveRecord::Base.connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
      rescue StandardError
        nil
      end
      before_fork

      tmp_dir = File.expand_path(File.join("tmp", "hurui_db"))
      FileUtils.mkdir_p(tmp_dir)

      slot_configs = { 0 => cfg.merge(database: db_path) }
      sqlite_files = []

      wal_src = "#{db_path}-wal"
      shm_src = "#{db_path}-shm"
      copy_wal = File.exist?(wal_src) && File.size(wal_src).positive?

      (1...worker_count).each do |slot|
        worker_db = File.join(tmp_dir, "hurui_#{token}_w#{slot}.sqlite3")
        fast_copy_file(db_path, worker_db)
        if copy_wal
          fast_copy_file(wal_src, "#{worker_db}-wal")
          fast_copy_file(shm_src, "#{worker_db}-shm") if File.exist?(shm_src)
        end
        sqlite_files << worker_db
        slot_configs[slot] = cfg.merge(database: worker_db)
      end

      WorkerPlan.new(
        adapter_kind: :sqlite,
        base_config: cfg,
        slot_configs: slot_configs,
        cloned_databases: [],
        sqlite_files: sqlite_files,
        uses_test_env_number: false
      )
    end

    # Uses APFS copy-on-write (`cp -c`) on macOS for large SQLite databases (>= 1 MiB)
    # so multi-megabyte DB clones are O(1) metadata copies, while keeping small DB copies
    # purely in-process via `FileUtils.cp` (zero subprocess overhead).
    COW_COPY_THRESHOLD_BYTES = 1_048_576

    def fast_copy_file(src, dst)
      if RUBY_PLATFORM.include?("darwin") &&
         File.size(src) >= COW_COPY_THRESHOLD_BYTES &&
         system("/bin/cp", "-c", src, dst, err: File::NULL, out: File::NULL)
        return
      end

      FileUtils.cp(src, dst)
    rescue StandardError
      FileUtils.cp(src, dst)
    end

    # ── PostgreSQL ────────────────────────────────────────────────────────────
    # Uses PostgreSQL's native `CREATE DATABASE ... WITH TEMPLATE ...` for fast,
    # exact schema + seed cloning, and `DROP DATABASE IF EXISTS ... WITH (FORCE)` on exit.
    def prepare_postgresql_clones(cfg, worker_count, token, stderr: $stderr)
      source_db = cfg[:database].to_s
      return nil if source_db.empty?

      slot_configs = { 0 => cfg }
      cloned = []

      # Disconnect from source_db and connect to maintenance DB (`postgres`) so WITH TEMPLATE succeeds.
      before_fork
      admin_cfg = cfg.merge(database: "postgres", schema_search_path: nil)

      begin
        ::ActiveRecord::Base.establish_connection(admin_cfg)
        conn = ::ActiveRecord::Base.connection

        # Ensure no lingering idle sessions on source_db block CREATE DATABASE WITH TEMPLATE.
        terminate_pg_backends(conn, source_db)

        (1...worker_count).each do |slot|
          clone_db = truncate_db_name("#{source_db}_h_#{token}_w#{slot}", 63)
          conn.execute(%(DROP DATABASE IF EXISTS "#{pg_ident(clone_db)}"))
          conn.execute(%(CREATE DATABASE "#{pg_ident(clone_db)}" WITH TEMPLATE "#{pg_ident(source_db)}"))
          cloned << clone_db
          slot_configs[slot] = cfg.merge(database: clone_db)
        end
      rescue StandardError => e
        stderr&.puts "[hurui] Warning: PostgreSQL worker DB cloning skipped (#{e.message}); falling back to shared DB."
        cleanup_postgresql_clones(
          WorkerPlan.new(adapter_kind: :postgresql, base_config: cfg, slot_configs: {}, cloned_databases: cloned,
                         sqlite_files: [], uses_test_env_number: false),
          stderr: stderr
        )
        return nil
      ensure
        before_fork
        ::ActiveRecord::Base.establish_connection(cfg)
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

    def cleanup_postgresql_clones(plan, stderr: $stderr)
      return if plan.cloned_databases.empty?

      before_fork
      admin_cfg = plan.base_config.merge(database: "postgres", schema_search_path: nil)
      ::ActiveRecord::Base.establish_connection(admin_cfg)

      run_with_pool_parallelism(plan.cloned_databases) do |conn, clone_db|
        conn.execute(%(DROP DATABASE IF EXISTS "#{pg_ident(clone_db)}" WITH (FORCE)))
      rescue StandardError
        # Fallback for PostgreSQL < 13 without WITH (FORCE)
        terminate_pg_backends(conn, clone_db)
        conn.execute(%(DROP DATABASE IF EXISTS "#{pg_ident(clone_db)}"))
      end
    rescue StandardError => e
      stderr&.puts "[hurui] Warning: failed to drop PostgreSQL worker DBs: #{e.message}"
    ensure
      before_fork
      begin
        ::ActiveRecord::Base.establish_connection(plan.base_config)
      rescue StandardError
        nil
      end
    end

    def terminate_pg_backends(conn, db_name)
      quoted = conn.quote(db_name)
      conn.execute(<<~SQL)
        SELECT pg_terminate_backend(pid)
        FROM pg_stat_activity
        WHERE datname = #{quoted} AND pid <> pg_backend_pid()
      SQL
    rescue StandardError
      nil
    end

    def pg_ident(name)
      name.to_s.gsub('"', '""')
    end

    # ── MySQL (mysql2 / trilogy) ──────────────────────────────────────────────
    # Pure ActiveRecord SQL schema + data clone (no `mysqldump` binary required).
    # Handles charset/collation, foreign keys, views, empty tables, and generated columns.
    def prepare_mysql_clones(cfg, worker_count, token, stderr: $stderr)
      source_db = cfg[:database].to_s
      return nil if source_db.empty?

      slot_configs = { 0 => cfg }
      cloned = []

      begin
        conn = ::ActiveRecord::Base.connection
        src_q = mysql_ident(source_db)

        db_create_row = conn.select_rows("SHOW CREATE DATABASE #{src_q}").first
        charset_clause = extract_mysql_charset_clause(db_create_row&.dig(1).to_s)

        table_rows = conn.select_rows("SHOW FULL TABLES FROM #{src_q}")
        base_tables = []
        views = []
        table_rows.each do |name, table_type|
          if table_type.to_s.upcase == "VIEW"
            views << name
          else
            base_tables << name
          end
        end

        table_defs = {}
        table_cols = {}
        non_empty_tables = {}

        base_tables.each do |tbl|
          tbl_q = mysql_ident(tbl)
          ddl = conn.select_rows("SHOW CREATE TABLE #{src_q}.#{tbl_q}").first[1]
          table_defs[tbl] = ddl

          has_rows = !conn.select_rows("SELECT 1 FROM #{src_q}.#{tbl_q} LIMIT 1").empty?
          non_empty_tables[tbl] = has_rows
          next unless has_rows

          # Exclude VIRTUAL/STORED GENERATED columns from INSERT column list.
          cols = conn.select_rows("SHOW COLUMNS FROM #{src_q}.#{tbl_q}").filter_map do |col_row|
            col_name = col_row[0]
            extra = col_row[5].to_s.upcase
            col_name unless extra.include?("GENERATED")
          end
          table_cols[tbl] = cols
        end

        view_defs = {}
        views.each do |vw|
          vw_q = mysql_ident(vw)
          ddl = conn.select_rows("SHOW CREATE VIEW #{src_q}.#{vw_q}").first[1]
          # Strip DEFINER clause and rewrite explicit source_db qualifications.
          cleaned = ddl.sub(/\ACREATE\s+ALGORITHM=\S+\s+DEFINER=\S+\s+SQL\s+SECURITY\s+\S+\s+VIEW/i, "CREATE VIEW")
          view_defs[vw] = cleaned
        end

        # Clone sequentially in the parent before forking workers so MySQL C extensions
        # (mysql2/trilogy/OpenSSL/DNS) are never used concurrently across threads pre-fork.
        (1...worker_count).each do |slot|
          clone_db = truncate_db_name("#{source_db}_h_#{token}_w#{slot}", 64)
          clone_q = mysql_ident(clone_db)

          conn.execute("DROP DATABASE IF EXISTS #{clone_q}")
          conn.execute("CREATE DATABASE #{clone_q} #{charset_clause}")
          cloned << clone_db

          begin
            conn.execute("SET FOREIGN_KEY_CHECKS = 0")
            # USE clone_db so unqualified REFERENCES in CREATE TABLE bind to clone_db.
            conn.execute("USE #{clone_q}")

            base_tables.each do |tbl|
              conn.execute(table_defs[tbl])
              next unless non_empty_tables[tbl]

              cols = table_cols[tbl]
              next if cols.nil? || cols.empty?

              col_list = cols.map { |c| mysql_ident(c) }.join(", ")
              tbl_q = mysql_ident(tbl)
              conn.execute("INSERT INTO #{clone_q}.#{tbl_q} (#{col_list}) SELECT #{col_list} FROM #{src_q}.#{tbl_q}")
            end

            views.each do |vw|
              rewritten = view_defs[vw].gsub("#{src_q}.", "#{clone_q}.")
              conn.execute(rewritten)
            end
          ensure
            begin
              conn.execute("SET FOREIGN_KEY_CHECKS = 1")
            rescue StandardError
              nil
            end
            begin
              conn.execute("USE #{src_q}")
            rescue StandardError
              nil
            end
          end

          slot_configs[slot] = cfg.merge(database: clone_db)
        end
      rescue StandardError => e
        stderr&.puts "[hurui] Warning: MySQL worker DB cloning skipped (#{e.message}); falling back to shared DB."
        cleanup_mysql_clones(
          WorkerPlan.new(adapter_kind: :mysql, base_config: cfg, slot_configs: {}, cloned_databases: cloned,
                         sqlite_files: [], uses_test_env_number: false),
          stderr: stderr
        )
        return nil
      end

      WorkerPlan.new(
        adapter_kind: :mysql,
        base_config: cfg,
        slot_configs: slot_configs,
        cloned_databases: cloned,
        sqlite_files: [],
        uses_test_env_number: false
      )
    end

    def cleanup_mysql_clones(plan, stderr: $stderr)
      return if plan.cloned_databases.empty?

      run_with_pool_parallelism(plan.cloned_databases) do |conn, clone_db|
        conn.execute("DROP DATABASE IF EXISTS #{mysql_ident(clone_db)}")
      end
    rescue StandardError => e
      stderr&.puts "[hurui] Warning: failed to drop MySQL worker DBs: #{e.message}"
    end

    # Executes `block.call(conn, item)` across bounded ActiveRecord connection pool threads
    # when multiple items and connections are available; falls back cleanly to sequential execution.
    def run_with_pool_parallelism(items, max_threads: 4, &block)
      return if items.empty?

      pool = ::ActiveRecord::Base.respond_to?(:connection_pool) ? ::ActiveRecord::Base.connection_pool : nil
      pool_size = pool.respond_to?(:size) ? pool.size.to_i : 1
      # Reserve 1 slot for the caller thread (which may already hold a checked-out connection).
      concurrency = [items.length, pool_size - 1, max_threads].min

      if concurrency <= 1 || !pool.respond_to?(:with_connection)
        conn = ::ActiveRecord::Base.connection
        items.each { |item| block.call(conn, item) }
        return
      end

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
        rescue StandardError => e
          err_mutex.synchronize { first_error ||= e }
        end
      end
      threads.each(&:join)
      raise first_error if first_error
    end

    def mysql_ident(name)
      "`#{name.to_s.gsub("`", "``")}`"
    end

    def extract_mysql_charset_clause(create_db_sql)
      charset = create_db_sql[/CHARACTER SET\s+(\w+)/i, 1]
      collate = create_db_sql[/COLLATE\s+(\w+)/i, 1]
      parts = []
      parts << "CHARACTER SET #{charset}" if charset
      parts << "COLLATE #{collate}" if collate
      parts.join(" ")
    end

    def truncate_db_name(name, max_len)
      return name if name.length <= max_len

      suffix = name[-16..]
      prefix = name[0...(max_len - suffix.length)]
      "#{prefix}#{suffix}"
    end
  end
end
