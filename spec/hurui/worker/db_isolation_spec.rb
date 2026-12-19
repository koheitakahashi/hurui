# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"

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
end
