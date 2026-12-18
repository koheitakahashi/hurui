# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"

RSpec.describe Hurui::DbIsolation do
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
    long = "a" * 80 + "_h_abcd1234_w2"
    truncated = described_class.truncate_db_name(long, 63)
    expect(truncated.length).to eq(63)
    expect(truncated).to end_with("_h_abcd1234_w2")

    clause = described_class.extract_mysql_charset_clause(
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

        resolved = described_class.resolve_sqlite_path("db/engine_test.sqlite3")
        expect(resolved).to eq(File.expand_path(sqlite_file))

        plan = described_class.prepare_sqlite_clones({ adapter: "sqlite3", database: "db/engine_test.sqlite3" }, 3, "abcd")
        expect(plan).not_to be_nil
        expect(plan.slot_configs[0][:database]).to eq(File.expand_path(sqlite_file))
        expect(plan.slot_configs[1][:database]).to start_with("/")
        expect(plan.slot_configs[2][:database]).to start_with("/")
        expect(plan.sqlite_files.length).to eq(2)
        expect(plan.sqlite_files.all? { |p| File.exist?(p) }).to be(true)

        described_class.cleanup(plan)
        expect(plan.sqlite_files.any? { |p| File.exist?(p) }).to be(false)
      end
    end
  end
end
