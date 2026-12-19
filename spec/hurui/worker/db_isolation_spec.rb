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
        expect(described_class.resolve_test_env_config(1, {})[:database]).to eq("db/engine_test2.sqlite3")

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

    plan = Hurui::Worker::DbIsolation::Adapters::Mysql.prepare({ adapter: "mysql2", database: "app_test" }, 2, "deadbeef")
    expect(plan).to be_nil
    expect(executed.any? { |sql| sql.start_with?("CREATE DATABASE `app_test_h_deadbeef_w0`") }).to be(true)
    expect(executed.count { |sql| sql == "DROP DATABASE IF EXISTS `app_test_h_deadbeef_w0`" }).to eq(2)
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
  end

  describe "transient_error?, prepare_workers, before_fork, and after_fork lifecycle" do
    it "detects transient DB error classes including subclasses" do
      expect(described_class.transient_error?(nil)).to be(false)
      expect(described_class.transient_error?(RuntimeError.new("plain"))).to be(false)

      ar_mod = Module.new
      deadlocked_klass = Class.new(StandardError)
      ar_mod.const_set(:Deadlocked, deadlocked_klass)
      stub_const("ActiveRecord", ar_mod)

      custom_sub = Class.new(deadlocked_klass)
      expect(described_class.transient_error?(deadlocked_klass.new("lock"))).to be(true)
      expect(described_class.transient_error?(custom_sub.new("sub lock"))).to be(true)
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
  end
end
