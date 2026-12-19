# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require "stringio"

RSpec.describe Hurui::Worker::DbIsolation do
  it "classifies sqlite, postgresql/postgis, and mysql/trilogy adapters" do
    expect(described_class.classify_adapter("sqlite3")).to eq(:sqlite)
    expect(described_class.classify_adapter("postgresql")).to eq(:postgresql)
    expect(described_class.classify_adapter("postgis")).to eq(:postgresql)
    expect(described_class.classify_adapter("mysql2")).to eq(:mysql)
    expect(described_class.classify_adapter("trilogy")).to eq(:mysql)
    expect(described_class.classify_adapter("unknown")).to be_nil
  end

  it "detects and renders TEST_ENV_NUMBER configs from config/database.yml" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("config")
        File.write("config/database.yml", <<~YAML)
          test:
            adapter: postgresql
            database: myapp_test<%= ENV['TEST_ENV_NUMBER'] %>
        YAML

        expect(described_class.database_yml_uses_test_env_number?).to be(true)
        expect(described_class.resolve_test_env_config(0, {})[:database]).to eq("myapp_test")
        expect(described_class.resolve_test_env_config(1, {})[:database]).to eq("myapp_test2")
        expect(described_class.resolve_test_env_config(2, {})[:database]).to eq("myapp_test3")
      end
    end
  end

  it "safely truncates long database names and extracts MySQL charset clauses" do
    long = "#{"a" * 80}_h_abcd1234_w2"
    truncated = described_class.truncate_db_name(long, 63)
    expect(truncated.length).to eq(63)
    expect(truncated).to end_with("_h_abcd1234_w2")

    clause = Hurui::Worker::DbIsolation::Adapters::Mysql.extract_charset_clause(
      "CREATE DATABASE `app_test` /*!40100 DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci */"
    )
    expect(clause).to eq("CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci")
  end

  it "resolves relative SQLite and database.yml paths via Rails.root for Rails engines / dummy apps" do
    Dir.mktmpdir do |dir|
      dummy_root = File.join(dir, "spec", "dummy")
      FileUtils.mkdir_p(File.join(dummy_root, "db"))
      FileUtils.mkdir_p(File.join(dummy_root, "config"))
      sqlite_file = File.join(dummy_root, "db", "engine_test.sqlite3")
      File.write(sqlite_file, "SQLite format 3\x00dummy")
      File.write(File.join(dummy_root, "config", "database.yml"), <<~YAML)
        test:
          adapter: sqlite3
          database: db/engine_test<%= ENV['TEST_ENV_NUMBER'] %>.sqlite3
      YAML

      fake_rails = Module.new
      fake_rails.define_singleton_method(:root) { dummy_root }
      stub_const("Rails", fake_rails)

      Dir.chdir(dir) do
        expect(described_class.database_yml_uses_test_env_number?).to be(true)
        expect(described_class.resolve_test_env_config(1, {})[:database]).to eq(File.expand_path(File.join(dummy_root, "db", "engine_test2.sqlite3")))

        resolved = Hurui::Worker::DbIsolation::Adapters::Sqlite.resolve_path("db/engine_test.sqlite3")
        expect(resolved).to eq(File.expand_path(sqlite_file))

        plan = Hurui::Worker::DbIsolation::Adapters::Sqlite.prepare({ adapter: "sqlite3", database: "db/engine_test.sqlite3" }, 3, "abcd")
        expect(plan).not_to be_nil
        expect(plan.slot_configs[0][:database]).to start_with("/")
        expect(plan.slot_configs[0][:database]).not_to eq(File.expand_path(sqlite_file))
        expect(plan.slot_configs[1][:database]).to start_with("/")
        expect(plan.slot_configs[2][:database]).to start_with("/")
        expect(plan.sqlite_files.length).to eq(3)
        expect(plan.sqlite_files.all? { |path| File.exist?(path) }).to be(true)

        described_class.cleanup(plan)
        expect(plan.sqlite_files.any? { |path| File.exist?(path) }).to be(false)
      end
    end
  end

  it "applies session-only SQLite PRAGMAs on primary and memory journal_mode only on cloned workers" do
    executed = []
    fake_conn = Object.new
    fake_conn.define_singleton_method(:execute) { |sql| executed << sql }
    fake_ar = Module.new
    fake_base = Module.new
    fake_base.define_singleton_method(:connection) { fake_conn }
    fake_ar.const_set(:Base, fake_base)
    stub_const("ActiveRecord", fake_ar)

    Hurui::Worker::DbIsolation::Adapters::Sqlite.apply_worker_pragmas(isolated_clone: false)
    expect(executed).to eq(["PRAGMA synchronous = OFF", "PRAGMA temp_store = MEMORY"])

    executed.clear
    Hurui::Worker::DbIsolation::Adapters::Sqlite.apply_worker_pragmas(isolated_clone: true)
    expect(executed).to eq([
                             "PRAGMA synchronous = OFF",
                             "PRAGMA temp_store = MEMORY",
                             "PRAGMA journal_mode = MEMORY"
                           ])
  end

  it "runs pool parallelism across multiple connections when pool size permits and falls back sequentially otherwise" do
    fake_ar = Module.new
    fake_base = Module.new
    fake_ar.const_set(:Base, fake_base)
    stub_const("ActiveRecord", fake_ar)

    seen_parallel = []
    mutex = Mutex.new
    fake_pool = Object.new
    fake_pool.define_singleton_method(:size) { 4 }
    fake_pool.define_singleton_method(:with_connection) { |&blk| blk.call(:pooled_conn) }
    fake_base.define_singleton_method(:connection_pool) { fake_pool }

    described_class.run_with_pool_parallelism([1, 2, 3]) do |conn, item|
      mutex.synchronize { seen_parallel << [conn, item] }
    end
    expect(seen_parallel.map(&:first).uniq).to eq([:pooled_conn])
    expect(seen_parallel.map(&:last).sort).to eq([1, 2, 3])

    seen_seq = []
    small_pool = Object.new
    small_pool.define_singleton_method(:size) { 1 }
    fake_base.define_singleton_method(:connection_pool) { small_pool }
    fake_base.define_singleton_method(:connection) { :single_conn }

    described_class.run_with_pool_parallelism([10, 20]) do |conn, item|
      seen_seq << [conn, item]
    end
    expect(seen_seq).to eq([[:single_conn, 10], [:single_conn, 20]])
  end

  it "drops partially created MySQL worker databases when table creation fails mid-clone" do
    executed = []
    fake_conn = Object.new
    fake_conn.define_singleton_method(:select_rows) do |sql|
      case sql
      when /\ASHOW CREATE DATABASE/ then [["app_test", "CREATE DATABASE `app_test`"]]
      when /\ASHOW FULL TABLES/ then [["users", "BASE TABLE"]]
      when /\ASHOW CREATE TABLE/ then [["users", "CREATE TABLE `users` (id INT)"]]
      else []
      end
    end
    fake_conn.define_singleton_method(:execute) do |sql|
      executed << sql
      raise StandardError, "table ddl failed" if sql.start_with?("CREATE TABLE")
    end

    fake_ar = Module.new
    fake_base = Module.new
    fake_base.define_singleton_method(:connection) { fake_conn }
    fake_ar.const_set(:Base, fake_base)
    stub_const("ActiveRecord", fake_ar)

    expect(described_class).not_to receive(:run_with_pool_parallelism)
    plan = Hurui::Worker::DbIsolation::Adapters::Mysql.prepare({ adapter: "mysql2", database: "app_test" }, 2, "deadbeef")
    expect(plan).to be_nil
    expect(executed.any? { |sql| sql.start_with?("CREATE DATABASE `app_test_h_deadbeef_w0`") }).to be(true)
    expect(executed.count { |sql| sql == "DROP DATABASE IF EXISTS `app_test_h_deadbeef_w0`" }).to eq(2)
  end

  it "removes partially copied SQLite worker files and empty temp directories on mid-copy Interrupt" do
    Dir.mktmpdir do |dir|
      src_db = File.join(dir, "test.sqlite3")
      File.binwrite(src_db, "SQLite format 3\0test")

      created_dirs = []
      allow(Dir).to receive(:mktmpdir).with("hurui_db_").and_wrap_original do |orig, *args|
        orig.call(*args).tap { |tmp| created_dirs << tmp }
      end
      allow(Hurui::Worker::DbIsolation::Adapters::Sqlite).to receive(:fast_copy_file) do |_src, dst|
        File.binwrite(dst, "partial")
        raise Interrupt, "ctrl-c"
      end

      expect do
        Hurui::Worker::DbIsolation::Adapters::Sqlite.prepare({ adapter: "sqlite3", database: src_db }, 2, "abcd1234")
      end.to raise_error(Interrupt)

      expect(created_dirs.length).to eq(1)
      expect(Dir.exist?(created_dirs.first)).to be(false)
    end
  end

  it "warns when multiple distinct ActiveRecord databases are configured" do
    require "stringio"
    err_io = StringIO.new
    logger = Hurui::Support::Logger.new(io: err_io)

    pool_a = Struct.new(:db_config).new(Struct.new(:database).new("primary_test"))
    pool_b = Struct.new(:db_config).new(Struct.new(:database).new("analytics_test"))
    fake_handler = Object.new
    fake_handler.define_singleton_method(:connection_pool_list) { |*_args| [pool_a, pool_b] }
    fake_ar = Module.new
    fake_base = Module.new
    fake_base.define_singleton_method(:connection_handler) { fake_handler }
    fake_ar.const_set(:Base, fake_base)
    stub_const("ActiveRecord", fake_ar)

    described_class.warn_if_multiple_databases!(logger)
    expect(err_io.string).to include("Multiple ActiveRecord databases detected")
    expect(err_io.string).to include("primary_test")
    expect(err_io.string).to include("analytics_test")
  end

  describe Hurui::Worker::DbIsolation::CleanupRegistry do
    it "only cleans up plans owned by the current pid and continues after per-entry failures" do
      plan_one = Object.new
      plan_two = Object.new
      cleaned = []

      allow(Hurui::Worker::DbIsolation).to receive(:cleanup) do |plan, **|
        cleaned << plan
        raise StandardError, "cleanup boom" if plan.equal?(plan_one)
      end

      described_class.register(plan_one)
      described_class.register(plan_two)
      begin
        described_class.cleanup_registered_plans!(current_pid: Process.pid + 999_999)
        expect(cleaned).to be_empty

        described_class.cleanup_registered_plans!(current_pid: Process.pid)
        expect(cleaned).to contain_exactly(plan_one, plan_two)
      ensure
        described_class.unregister(plan_one)
        described_class.unregister(plan_two)
      end
    end
  end

  describe Hurui::Worker::DbIsolation::Adapters::Postgresql do
    def build_fake_pg_ar(executed:, established:, fail_on: nil, fail_maintenance: nil)
      fake_conn = Object.new
      fake_conn.define_singleton_method(:quote) { |val| "'#{val.to_s.gsub("'", "''")}'" }
      fake_conn.define_singleton_method(:execute) do |sql|
        executed << sql
        raise StandardError, "pg boom" if fail_on&.call(sql)

        []
      end

      fake_handler = Object.new
      fake_handler.define_singleton_method(:clear_all_connections!) { |*_args| nil }
      fake_handler.define_singleton_method(:connection_pool_list) { |*_args| [] }

      fake_base = Module.new
      fake_base.define_singleton_method(:connection_handler) { fake_handler }
      fake_base.define_singleton_method(:connection) { fake_conn }
      fake_base.define_singleton_method(:establish_connection) do |cfg|
        established << cfg
        raise StandardError, "maintenance db unavailable" if fail_maintenance&.call(cfg)
      end

      fake_ar = Module.new
      fake_ar.const_set(:Base, fake_base)
      fake_ar
    end

    it "prepares cloned databases via TEMPLATE, falls back to template1, escapes identifiers, and drops via FORCE or fallback" do
      executed = []
      established = []
      fake_ar = build_fake_pg_ar(
        executed: executed,
        established: established,
        fail_maintenance: ->(cfg) { cfg[:database] == "postgres" }
      )
      stub_const("ActiveRecord", fake_ar)

      base_cfg = { adapter: "postgresql", database: "app\"test" }
      expect(described_class.prepare({ adapter: "postgresql", database: "" }, 2, "tok")).to be_nil

      plan = described_class.prepare(base_cfg, 2, "abcd1234", maintenance_db: "postgres")
      expect(plan).not_to be_nil
      expect(plan.adapter_kind).to eq(:postgresql)
      expect(plan.cloned_databases).to eq(["app\"test_h_abcd1234_w0", "app\"test_h_abcd1234_w1"])
      expect(plan.slot_configs[0][:database]).to eq("app\"test_h_abcd1234_w0")
      expect(plan.slot_configs[1][:database]).to eq("app\"test_h_abcd1234_w1")
      expect(established.map { |cfg| cfg[:database] }).to include("postgres", "template1", "app\"test")
      expect(executed.any? { |sql| sql.include?("pg_terminate_backend") }).to be(true)
      expect(executed.any? { |sql| sql.include?(%(CREATE DATABASE "app""test_h_abcd1234_w0" WITH TEMPLATE "app""test")) }).to be(true)

      executed.clear
      established.clear
      described_class.cleanup(plan, maintenance_db: "postgres")
      expect(executed.any? { |sql| sql.include?("DROP DATABASE IF EXISTS") && sql.include?("WITH (FORCE)") }).to be(true)

      fallback_executed = []
      fallback_established = []
      fallback_ar = build_fake_pg_ar(
        executed: fallback_executed,
        established: fallback_established,
        fail_on: ->(sql) { sql.include?("WITH (FORCE)") }
      )
      stub_const("ActiveRecord", fallback_ar)

      described_class.cleanup(plan, maintenance_db: "postgres")
      expect(fallback_executed.any? { |sql| sql.include?("pg_terminate_backend") }).to be(true)
      expect(fallback_executed.any? { |sql| sql.start_with?("DROP DATABASE IF EXISTS") && !sql.include?("FORCE") }).to be(true)
    end

    it "rolls back partially cloned PostgreSQL databases when creation fails mid-prepare" do
      executed = []
      established = []
      err_io = StringIO.new
      logger = Hurui::Support::Logger.new(io: err_io)
      fake_ar = build_fake_pg_ar(
        executed: executed,
        established: established,
        fail_on: ->(sql) { sql.include?("_w1") && sql.start_with?("CREATE DATABASE") }
      )
      stub_const("ActiveRecord", fake_ar)

      plan = described_class.prepare({ adapter: "postgresql", database: "app_test" }, 2, "deadbeef", logger: logger)
      expect(plan).to be_nil
      expect(err_io.string).to include("PostgreSQL worker DB cloning skipped")
      expect(executed.any? { |sql| sql.include?("DROP DATABASE IF EXISTS \"app_test_h_deadbeef_w0\" WITH (FORCE)") }).to be(true)
      expect(established.last[:database]).to eq("app_test")
    end

    it "disables statement_timeout and lock_timeout on maintenance connections and drops partial clones on Interrupt" do
      executed = []
      established = []
      fake_ar = build_fake_pg_ar(
        executed: executed,
        established: established
      )
      stub_const("ActiveRecord", fake_ar)

      base_cfg = { adapter: "postgresql", database: "app_test", variables: { statement_timeout: 50, lock_timeout: 100, application_name: "app" } }
      plan = described_class.prepare(base_cfg, 1, "abcd1234")
      expect(plan).not_to be_nil
      maint_cfg = established.find { |cfg| cfg[:database] == "postgres" }
      expect(maint_cfg[:variables]).to eq({ application_name: "app", "statement_timeout" => 0, "lock_timeout" => 0 })
      expect(maint_cfg[:variables]).not_to have_key(:statement_timeout)
      expect(maint_cfg[:variables]).not_to have_key(:lock_timeout)
      expect(base_cfg[:variables]).to eq({ statement_timeout: 50, lock_timeout: 100, application_name: "app" })
      expect(executed).to include("SET statement_timeout = 0", "SET lock_timeout = 0")

      int_executed = []
      int_established = []
      int_ar = build_fake_pg_ar(
        executed: int_executed,
        established: int_established,
        fail_on: ->(sql) { raise Interrupt, "ctrl-c" if sql.include?("_w1") && sql.start_with?("CREATE DATABASE") }
      )
      stub_const("ActiveRecord", int_ar)

      expect { described_class.prepare({ adapter: "postgresql", database: "app_test" }, 2, "int12345") }.to raise_error(Interrupt)
      expect(int_executed.any? { |sql| sql.include?("DROP DATABASE IF EXISTS \"app_test_h_int12345_w0\" WITH (FORCE)") }).to be(true)
    end
  end

  describe Hurui::Worker::DbIsolation::Adapters::Mysql do
    it "clones base tables, rows (excluding generated columns), views, and charset clause, then cleans up" do
      executed = []
      fake_conn = Object.new
      fake_conn.define_singleton_method(:select_rows) do |sql|
        case sql
        when /\ASHOW CREATE DATABASE/
          [["app`test", "CREATE DATABASE `app``test` /*!40100 DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci */"]]
        when /\ASHOW FULL TABLES/
          [["users", "BASE TABLE"], ["active_users", "VIEW"]]
        when /\ASHOW CREATE TABLE/
          [["users", "CREATE TABLE `users` (`id` INT, `name` VARCHAR(255), `upper_name` VARCHAR(255) GENERATED ALWAYS AS (UPPER(name)))"]]
        when /\ASELECT 1 FROM/
          [[1]]
        when /\ASHOW COLUMNS/
          [["id", "int", "NO", "PRI", nil, ""], ["name", "varchar", "YES", "", nil, ""], ["upper_name", "varchar", "YES", "", nil, "VIRTUAL GENERATED"]]
        when /\ASHOW CREATE VIEW/
          view_ddl = "CREATE ALGORITHM=UNDEFINED DEFINER=`root`@`localhost` SQL SECURITY DEFINER " \
                     "VIEW `active_users` AS select `app``test`.`users`.`id` from `app``test`.`users`"
          [["active_users", view_ddl]]
        else
          []
        end
      end
      fake_conn.define_singleton_method(:execute) { |sql| executed << sql }

      fake_base = Module.new
      fake_base.define_singleton_method(:connection) { fake_conn }
      fake_ar = Module.new
      fake_ar.const_set(:Base, fake_base)
      stub_const("ActiveRecord", fake_ar)

      expect(described_class.prepare({ adapter: "mysql2", database: "" }, 2, "tok")).to be_nil
      plan = described_class.prepare({ adapter: "mysql2", database: "app`test" }, 2, "cafe1234")
      expect(plan).not_to be_nil
      expect(plan.adapter_kind).to eq(:mysql)
      expect(plan.cloned_databases).to eq(["app`test_h_cafe1234_w0", "app`test_h_cafe1234_w1"])
      expect(executed.any? { |sql| sql.include?("CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci") }).to be(true)
      expect(executed.any? { |sql| sql.include?("INSERT INTO `app``test_h_cafe1234_w0`.`users` (`id`, `name`)") }).to be(true)
      expect(executed.none? { |sql| sql.include?("INSERT INTO") && sql.include?("upper_name") }).to be(true)
      expect(executed.any? { |sql| sql.start_with?("CREATE VIEW `active_users`") && sql.include?("`app``test_h_cafe1234_w0`.") }).to be(true)

      executed.clear
      described_class.cleanup(plan)
      expect(executed).to eq([
                               "DROP DATABASE IF EXISTS `app``test_h_cafe1234_w0`",
                               "DROP DATABASE IF EXISTS `app``test_h_cafe1234_w1`"
                             ])
    end

    it "preserves DEFAULT_GENERATED columns, handles nested views, quoted DEFINER with spaces, triggers, and cleans up on Interrupt" do
      executed = []
      created_views = {}
      fake_conn = Object.new
      fake_conn.define_singleton_method(:select_rows) do |sql|
        case sql
        when /\ASHOW CREATE DATABASE/
          [["app_test", "CREATE DATABASE `app_test`"]]
        when /\ASHOW FULL TABLES/
          [["orders", "BASE TABLE"], ["a_summary_view", "VIEW"], ["z_base_view", "VIEW"]]
        when /\ASHOW CREATE TABLE/
          table_ddl = "CREATE TABLE `orders` (`id` INT, `uid` VARCHAR(36) DEFAULT (UUID()), " \
                      "`created_at` TIMESTAMP DEFAULT CURRENT_TIMESTAMP, `gen` INT GENERATED ALWAYS AS (id + 1) STORED)"
          [["orders", table_ddl]]
        when /\ASELECT 1 FROM/
          [[1]]
        when /\ASHOW COLUMNS/
          [
            ["id", "int", "NO", "PRI", nil, ""],
            ["uid", "varchar(36)", "YES", "", "uuid()", "DEFAULT_GENERATED"],
            ["created_at", "timestamp", "YES", "", "CURRENT_TIMESTAMP", "DEFAULT_GENERATED on update CURRENT_TIMESTAMP"],
            ["gen", "int", "YES", "", nil, "STORED GENERATED"]
          ]
        when /\ASHOW CREATE VIEW `app_test`\.`a_summary_view`/
          ddl = "CREATE ALGORITHM=UNDEFINED DEFINER=`view user`@`%` SQL SECURITY DEFINER VIEW `a_summary_view` AS select * from `app_test`.`z_base_view`"
          [["a_summary_view", ddl]]
        when /\ASHOW CREATE VIEW `app_test`\.`z_base_view`/
          ddl = "CREATE ALGORITHM=UNDEFINED DEFINER=`root`@`localhost` SQL SECURITY DEFINER VIEW `z_base_view` AS select * from `app_test`.`orders`"
          [["z_base_view", ddl]]
        when /\ASHOW TRIGGERS/
          [%w[trg_orders_audit INSERT orders]]
        when /\ASHOW CREATE TRIGGER/
          ddl = "CREATE DEFINER=`trig user`@`%` TRIGGER `trg_orders_audit` AFTER INSERT ON `orders` FOR EACH ROW BEGIN END"
          [["trg_orders_audit", "", ddl]]
        else
          []
        end
      end
      fake_conn.define_singleton_method(:execute) do |sql|
        executed << sql
        raise StandardError, "Table 'z_base_view' doesn't exist" if sql.start_with?("CREATE VIEW `a_summary_view`") && !created_views[:z_base_view]

        created_views[:z_base_view] = true if sql.start_with?("CREATE VIEW `z_base_view`")
      end

      fake_base = Module.new
      fake_base.define_singleton_method(:connection) { fake_conn }
      fake_ar = Module.new
      fake_ar.const_set(:Base, fake_base)
      stub_const("ActiveRecord", fake_ar)

      plan = described_class.prepare({ adapter: "trilogy", database: "app_test" }, 1, "feed1234")
      expect(plan).not_to be_nil
      expect(executed).to include("INSERT INTO `app_test_h_feed1234_w0`.`orders` (`id`, `uid`, `created_at`) SELECT `id`, `uid`, `created_at` FROM `app_test`.`orders`")
      expect(executed.any? { |sql| sql.start_with?("CREATE VIEW `a_summary_view`") && !sql.include?("DEFINER=") }).to be(true)
      expect(executed.any? { |sql| sql.start_with?("CREATE TRIGGER `trg_orders_audit`") && !sql.include?("DEFINER=") }).to be(true)

      interrupt_executed = []
      slot_creates = 0
      interrupt_conn = Object.new
      interrupt_conn.define_singleton_method(:select_rows) do |sql|
        case sql
        when /\ASHOW CREATE DATABASE/ then [["app_test", "CREATE DATABASE `app_test`"]]
        when /\ASHOW FULL TABLES/ then [["orders", "BASE TABLE"]]
        when /\ASHOW CREATE TABLE/ then [["orders", "CREATE TABLE `orders` (`id` INT)"]]
        else []
        end
      end
      interrupt_conn.define_singleton_method(:execute) do |sql|
        interrupt_executed << sql
        return unless sql.start_with?("CREATE DATABASE ")

        slot_creates += 1
        raise Interrupt, "ctrl-c" if slot_creates == 2
      end
      fake_base.define_singleton_method(:connection) { interrupt_conn }

      expect { described_class.prepare({ adapter: "trilogy", database: "app_test" }, 2, "int12345") }.to raise_error(Interrupt)
      expect(interrupt_executed.count("DROP DATABASE IF EXISTS `app_test_h_int12345_w0`")).to eq(2)
    end
  end

  describe "transient_error?, prepare_workers, before_fork, and after_fork lifecycle" do
    it "detects transient DB error classes including subclasses, included modules, and wrapped causes" do
      expect(described_class.transient_error?(nil)).to be(false)
      expect(described_class.transient_error?(RuntimeError.new("plain"))).to be(false)

      ar_mod = Module.new
      deadlocked_klass = Class.new(StandardError)
      conn_failed_klass = Class.new(StandardError)
      ar_mod.const_set(:Deadlocked, deadlocked_klass)
      ar_mod.const_set(:ConnectionFailed, conn_failed_klass)
      stub_const("ActiveRecord", ar_mod)

      trilogy_mod = Module.new
      trilogy_conn_err = Module.new
      trilogy_eof = Class.new(StandardError) { include trilogy_conn_err }
      trilogy_mod.const_set(:ConnectionError, trilogy_conn_err)
      trilogy_mod.const_set(:EOFError, trilogy_eof)
      stub_const("Trilogy", trilogy_mod)

      custom_sub = Class.new(deadlocked_klass)
      expect(described_class.transient_error?(deadlocked_klass.new("lock"))).to be(true)
      expect(described_class.transient_error?(custom_sub.new("sub lock"))).to be(true)
      expect(described_class.transient_error?(conn_failed_klass.new("conn"))).to be(true)
      expect(described_class.transient_error?(trilogy_eof.new("eof"))).to be(true)

      wrapped = begin
        begin
          raise trilogy_eof, "inner eof"
        rescue trilogy_eof
          raise "outer wrapper"
        end
      rescue RuntimeError => error
        error
      end
      expect(described_class.transient_error?(wrapped)).to be(true)
    end

    it "ignores commented TEST_ENV_NUMBER, handles url: and YAML symbols in database.yml, and truncates multibyte DB names by bytesize" do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          FileUtils.mkdir_p("config")
          File.write("config/database.yml", <<~YAML)
            test:
              # database: app_test<%= ENV['TEST_ENV_NUMBER'] %>
              adapter: sqlite3
              database: storage/test.sqlite3
          YAML
          expect(described_class.database_yml_uses_test_env_number?).to be(false)

          File.write("config/database.yml", <<~YAML)
            test:
              adapter: mysql2
              ssl_mode: :disabled
              database: app_test<%= ENV['TEST_ENV_NUMBER'] %>
          YAML
          expect(described_class.database_yml_uses_test_env_number?).to be(true)
          expect(described_class.resolve_test_env_config(1, {})[:database]).to eq("app_test2")
          expect(described_class.resolve_test_env_config(1, {})[:ssl_mode]).to eq(:disabled)

          File.write("config/database.yml", <<~YAML)
            test:
              url: postgres://user:pass@localhost:5432/app_test<%= ENV['TEST_ENV_NUMBER'] %>
          YAML
          expect(described_class.database_yml_uses_test_env_number?).to be(true)
          resolved_url_cfg = described_class.resolve_test_env_config(1, {})
          expect(resolved_url_cfg[:database] || resolved_url_cfg[:url]).to include("app_test2")
        end
      end

      utf8_name = "#{"あ" * 25}_h_abcd1234_w0"
      truncated = described_class.truncate_db_name(utf8_name, 63)
      expect(truncated.bytesize).to be <= 63
      expect(truncated).to end_with("_h_abcd1234_w0")
    end

    it "re-establishes secondary reading role pools pointing to the primary database in after_fork" do
      established_pools = []
      base_established = []

      pool_config_reading = Struct.new(:connection_descriptor).new(Struct.new(:name).new("ApplicationRecord"))
      reading_db_cfg = Struct.new(:database, :configuration_hash).new(
        "/tmp/primary.sqlite3",
        { adapter: "sqlite3", database: "/tmp/primary.sqlite3", replica: true }
      )
      reading_pool = Struct.new(:db_config, :pool_config, :role, :shard).new(reading_db_cfg, pool_config_reading, :reading, :default)

      fake_handler = Object.new
      fake_handler.define_singleton_method(:connection_pool_list) { |*_args| [reading_pool] }
      fake_handler.define_singleton_method(:establish_connection) do |cfg, owner_name:, role:, shard:|
        established_pools << { cfg: cfg, owner_name: owner_name, role: role, shard: shard }
      end

      fake_conn = Object.new
      fake_conn.define_singleton_method(:execute) { |_sql| nil }

      fake_base = Module.new
      fake_base.define_singleton_method(:connection_handler) { fake_handler }
      fake_base.define_singleton_method(:connection) { fake_conn }
      fake_base.define_singleton_method(:establish_connection) { |cfg| base_established << cfg }

      fake_ar = Module.new
      fake_ar.const_set(:Base, fake_base)
      stub_const("ActiveRecord", fake_ar)

      plan = described_class::WorkerPlan.new(
        adapter_kind: :sqlite,
        base_config: { adapter: "sqlite3", database: "/tmp/primary.sqlite3" },
        slot_configs: { 0 => { adapter: "sqlite3", database: "/tmp/clone_w0.sqlite3" } },
        cloned_databases: [],
        sqlite_files: ["/tmp/clone_w0.sqlite3"],
        uses_test_env_number: false
      )

      described_class.after_fork(worker_index: 0, total_workers: 2, plan: plan)
      expect(base_established).to eq([{ adapter: "sqlite3", database: "/tmp/clone_w0.sqlite3" }])
      expect(established_pools).to eq([
                                        {
                                          cfg: { adapter: "sqlite3", database: "/tmp/clone_w0.sqlite3", replica: true },
                                          owner_name: "ApplicationRecord",
                                          role: :reading,
                                          shard: :default
                                        }
                                      ])

      stub_const("LegacyApplicationRecord", Class.new)
      legacy_pool_cfg = Struct.new(:connection_class).new(LegacyApplicationRecord)
      expect(described_class.pool_owner_name(legacy_pool_cfg)).to eq("LegacyApplicationRecord")
      string_pool_cfg = Struct.new(:connection_class).new("PrimaryRecord")
      expect(described_class.pool_owner_name(string_pool_cfg)).to eq("PrimaryRecord")
    end

    it "orchestrates prepare_workers, before_fork, after_fork, and legacy connection_config fallback" do
      Dir.mktmpdir do |dir|
        db_file = File.join(dir, "test.sqlite3")
        File.write(db_file, "SQLite format 3\x00test")
        established = []
        executed = []
        disconnected = 0
        cleared = 0

        fake_pool = Object.new
        fake_pool.define_singleton_method(:disconnect!) { disconnected += 1 }
        fake_pool.define_singleton_method(:db_config) { Struct.new(:database).new(db_file) }

        fake_handler = Object.new
        fake_handler.define_singleton_method(:clear_all_connections!) do |*args|
          raise ArgumentError, "no args" unless args.empty?

          cleared += 1
        end
        fake_handler.define_singleton_method(:connection_pool_list) do |*args|
          raise ArgumentError, "no args" unless args.empty?

          [fake_pool]
        end

        fake_conn = Object.new
        fake_conn.define_singleton_method(:execute) { |sql| executed << sql }

        fake_base = Module.new
        fake_base.define_singleton_method(:connection_handler) { fake_handler }
        fake_base.define_singleton_method(:connection_config) { { adapter: "sqlite3", database: db_file } }
        fake_base.define_singleton_method(:connection) { fake_conn }
        fake_base.define_singleton_method(:establish_connection) { |cfg| established << cfg }

        fake_ar = Module.new
        fake_ar.const_set(:Base, fake_base)
        stub_const("ActiveRecord", fake_ar)

        Dir.chdir(dir) do
          expect(described_class.prepare_workers(worker_count: 1)).to be_nil
          expect(described_class.prepare_workers(worker_count: 2, copy_worker_databases: false)).to be_nil

          plan = described_class.prepare_workers(worker_count: 2, copy_worker_databases: true)
          expect(plan).not_to be_nil
          expect(cleared).to be >= 1
          expect(disconnected).to be >= 1

          prev_env = ENV.fetch("TEST_ENV_NUMBER", nil)
          begin
            ENV.delete("TEST_ENV_NUMBER")
            described_class.after_fork(worker_index: 1, total_workers: 2, plan: plan)
            expect(ENV.fetch("TEST_ENV_NUMBER")).to eq("2")
            expect(established.last).to eq(plan.slot_configs[1])
            expect(executed).to include("PRAGMA journal_mode = MEMORY")
          ensure
            prev_env.nil? ? ENV.delete("TEST_ENV_NUMBER") : ENV["TEST_ENV_NUMBER"] = prev_env
            described_class.cleanup(plan)
          end
        end
      end
    end
  end

  describe "real ActiveRecord + SQLite multi-worker E2E isolation" do
    let(:exe) { File.expand_path("../../../exe/hurui", __dir__) }

    it "runs parallel multi-worker mutation testing against a real SQLite database without lock errors or leaking clones" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "db"))
        FileUtils.mkdir_p(File.join(dir, "lib"))
        FileUtils.mkdir_p(File.join(dir, "spec"))
        sqlite_tmp = File.join(dir, "tmp/worker_dbs")

        File.write(File.join(dir, "spec/spec_helper.rb"), <<~RUBY)
          require "active_record"
          $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

          db_path = File.expand_path("../db/test.sqlite3", __dir__)
          ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: db_path)
          ActiveRecord::Migration.verbose = false
          ActiveRecord::Schema.define do
            create_table :orders, force: true do |table|
              table.integer :amount_cents, null: false
              table.string :status, null: false
            end
          end
          ActiveRecord::Base.connection.execute("INSERT INTO orders (amount_cents, status) VALUES (1000, 'seed')")
        RUBY

        File.write(File.join(dir, "lib/order_record.rb"), <<~RUBY)
          # frozen_string_literal: true

          class OrderRecord < ActiveRecord::Base
            self.table_name = "orders"

            def self.create_paid!(amount_cents)
              return nil if amount_cents <= 0

              create!(amount_cents: amount_cents, status: "paid")
            end

            def large?
              amount_cents >= 500
            end
          end
        RUBY

        File.write(File.join(dir, "spec/order_record_spec.rb"), <<~RUBY)
          # frozen_string_literal: true

          require "spec_helper"
          require "order_record"

          RSpec.describe OrderRecord do
            around do |example|
              ActiveRecord::Base.transaction do
                example.run
                raise ActiveRecord::Rollback
              end
            end

            it "creates paid orders for positive amounts, sees the cloned seed row, and uses an isolated worker DB" do
              if $__hurui_m && $__hurui_m != 0
                File.open(ENV.fetch("HURUI_DB_LOG"), "a") do |file|
                  file.puts(ActiveRecord::Base.connection_db_config.database)
                end
              end

              expect(described_class.where(status: "seed").count).to eq(1)
              expect(described_class.create_paid!(0)).to be_nil
              expect(described_class.create_paid!(-10)).to be_nil
              order = described_class.create_paid!(600)
              expect(order).to be_persisted
              expect(order.status).to eq("paid")
              expect(order.large?).to be(true)
              expect(described_class.create_paid!(499).large?).to be(false)
              expect(described_class.create_paid!(500).large?).to be(true)
            end
          end
        RUBY

        db_log = File.join(dir, "worker_dbs.log")
        out, err, status = Open3.capture3(
          { "HURUI_DB_LOG" => db_log },
          RbConfig.ruby, exe, "run", "lib/order_record.rb",
          "-j", "2", "--sqlite-tmp-dir", sqlite_tmp, "--format", "json", "--no-progress",
          chdir: dir
        )

        expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"
        data = JSON.parse(out)
        expect(data["baseline_failed"]).to be(false)
        expect(data.dig("summary", "errors")).to eq(0)
        expect(data.dig("summary", "timeouts")).to eq(0)
        expect(data.dig("summary", "killed")).to be >= 8
        expect(Dir.exist?(sqlite_tmp)).to be(true)

        used_dbs = File.readlines(db_log, chomp: true).uniq
        expect(used_dbs.length).to eq(2)
        expect(used_dbs).to all(start_with(File.expand_path(sqlite_tmp)))
        expect(Dir.glob(File.join(sqlite_tmp, "*.sqlite3*"))).to be_empty
      end
    end
  end

  describe "config.root propagation" do
    it "resolves config/database.yml and SQLite database/tmp_dir paths relative to config.root" do
      Dir.mktmpdir do |outer|
        engine_root = File.join(outer, "engines", "billing")
        FileUtils.mkdir_p(File.join(engine_root, "config"))
        FileUtils.mkdir_p(File.join(engine_root, "db"))
        File.write(File.join(engine_root, "config", "database.yml"), <<~YAML)
          test:
            adapter: postgresql
            database: billing_test<%= ENV['TEST_ENV_NUMBER'] %>
        YAML
        sqlite_src = File.join(engine_root, "db", "billing_test.sqlite3")
        File.binwrite(sqlite_src, "SQLite format 3\0test")

        Dir.chdir(outer) do
          expect(described_class.database_yml_path(root: engine_root)).to eq(File.join(engine_root, "config", "database.yml"))
          expect(described_class.database_yml_uses_test_env_number?(root: engine_root)).to be(true)
          expect(described_class.resolve_test_env_config(1, {}, root: engine_root)[:database]).to eq("billing_test2")

          resolved_db = described_class::Adapters::Sqlite.resolve_path("db/billing_test.sqlite3", root: engine_root)
          expect(resolved_db).to eq(File.expand_path(sqlite_src))

          plan = described_class::Adapters::Sqlite.prepare(
            { adapter: "sqlite3", database: "db/billing_test.sqlite3" },
            2,
            "root1234",
            tmp_dir: "tmp/worker_dbs",
            root: engine_root
          )
          expect(plan).not_to be_nil
          expected_dir = File.expand_path(File.join(engine_root, "tmp", "worker_dbs"))
          expect(plan.sqlite_files).to all(start_with(expected_dir))
          expect(plan.sqlite_files).to all(satisfy { |path| File.exist?(path) })
          described_class::Adapters::Sqlite.cleanup(plan)
          expect(plan.sqlite_files).to all(satisfy { |path| !File.exist?(path) })
        end
      end
    end

    it "resolves relative SQLite paths in TEST_ENV_NUMBER database.yml relative to config.root via prepare_workers" do
      Dir.mktmpdir do |outer|
        engine_root = File.join(outer, "engines", "billing")
        FileUtils.mkdir_p(File.join(engine_root, "config"))
        File.write(File.join(engine_root, "config", "database.yml"), <<~YAML)
          test:
            adapter: sqlite3
            database: db/test<%= ENV['TEST_ENV_NUMBER'] %>.sqlite3
        YAML

        fake_db_cfg = Struct.new(:configuration_hash).new({ adapter: "sqlite3", database: "db/test.sqlite3" })
        fake_handler = Object.new
        fake_base = Module.new
        fake_base.define_singleton_method(:connection_handler) { fake_handler }
        fake_base.define_singleton_method(:connection_db_config) { fake_db_cfg }
        fake_ar = Module.new
        fake_ar.const_set(:Base, fake_base)
        stub_const("ActiveRecord", fake_ar)

        Dir.chdir(outer) do
          cfg = Hurui::Config.new(root: engine_root)
          plan = described_class.prepare_workers(worker_count: 2, config: cfg)
          expect(plan).not_to be_nil
          expect(plan.uses_test_env_number).to be(true)
          expect(plan.slot_configs[0][:database]).to eq(File.expand_path(File.join(engine_root, "db", "test.sqlite3")))
          expect(plan.slot_configs[1][:database]).to eq(File.expand_path(File.join(engine_root, "db", "test2.sqlite3")))
        end
      end
    end

    it "falls back to cloning when TEST_ENV_NUMBER worker databases are not yet provisioned" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "config"))
        FileUtils.mkdir_p(File.join(dir, "db"))
        base_db = File.join(dir, "db", "test.sqlite3")
        File.binwrite(base_db, "SQLite format 3\0test")
        File.write(File.join(dir, "config", "database.yml"), <<~YAML)
          test:
            adapter: sqlite3
            database: db/test<%= ENV['TEST_ENV_NUMBER'] %>.sqlite3
        YAML

        fake_conn = Object.new
        fake_conn.define_singleton_method(:execute) { |_sql| nil }
        fake_db_cfg = Struct.new(:configuration_hash).new({ adapter: "sqlite3", database: "db/test.sqlite3" })
        fake_handler = Object.new
        fake_base = Module.new
        fake_base.define_singleton_method(:connection_handler) { fake_handler }
        fake_base.define_singleton_method(:connection_db_config) { fake_db_cfg }
        fake_base.define_singleton_method(:connection) { fake_conn }
        fake_ar = Module.new
        fake_ar.const_set(:Base, fake_base)
        stub_const("ActiveRecord", fake_ar)

        cfg = Hurui::Config.new(root: dir)
        plan = described_class.prepare_workers(worker_count: 2, copy_worker_databases: true, config: cfg)
        expect(plan).not_to be_nil
        expect(plan.uses_test_env_number).to be(false)
        expect(plan.sqlite_files.length).to eq(2)
        described_class.cleanup(plan)
      end
    end

    it "detects missing slot 0 worker databases when base_database exists for both SQL and SQLite" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "db"))
        base_db = File.join(dir, "db", "test.sqlite3")
        File.binwrite(base_db, "SQLite format 3\0test")
        slot_zero = File.join(dir, "db", "test_1.sqlite3")
        slot_one = File.join(dir, "db", "test_2.sqlite3")
        File.binwrite(slot_one, "SQLite format 3\0slot1")

        sqlite_missing = described_class::TestEnvConfig.missing_worker_databases(
          :sqlite,
          { 0 => { database: slot_zero }, 1 => { database: slot_one } },
          base_database: "db/test.sqlite3",
          root: dir
        )
        expect(sqlite_missing).to eq([slot_zero])
      end

      fake_conn = Object.new
      fake_conn.define_singleton_method(:quote) { |val| "'#{val}'" }
      fake_conn.define_singleton_method(:select_values) { |_sql| %w[app_test app_test_2] }
      fake_base = Module.new
      fake_base.define_singleton_method(:connection) { fake_conn }
      fake_ar = Module.new
      fake_ar.const_set(:Base, fake_base)
      stub_const("ActiveRecord", fake_ar)

      pg_missing = described_class::TestEnvConfig.missing_worker_databases(
        :postgresql,
        { 0 => { database: "app_test_1" }, 1 => { database: "app_test_2" } },
        base_database: "app_test"
      )
      expect(pg_missing).to eq(["app_test_1"])
    end
  end
end
