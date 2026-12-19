# frozen_string_literal: true

require "erb"
require "yaml"

module Hurui
  module Worker
    module DbIsolation
      # Resolves `config/database.yml` entries for `TEST_ENV_NUMBER` pre-provisioned worker isolation.
      #
      # @api private
      module TestEnvConfig
        module_function

        def database_yml_path(root: nil)
          candidates = []
          candidates << File.join(root.to_s, "config", "database.yml") if root && !root.to_s.empty?
          rails_db_path = rails_configured_database_yml_path
          candidates << rails_db_path if rails_db_path
          candidates << File.join(::Rails.root.to_s, "config", "database.yml") if rails_root_path
          candidates << File.join("config", "database.yml")
          candidates.uniq.find { |path| File.exist?(path) }
        rescue StandardError
          nil
        end

        def uses_test_env_number?(root: nil)
          path = database_yml_path(root: root)
          return false unless path

          raw = File.read(path)
          return false unless raw.include?("TEST_ENV_NUMBER")

          slot_zero = render_target_config(raw, slot: 0, root: root)
          slot_one = render_target_config(raw, slot: 1, root: root)
          return false unless slot_zero && slot_one

          slot_zero[:database] != slot_one[:database] || slot_zero[:url] != slot_one[:url]
        rescue StandardError
          false
        end

        def resolve(slot, fallback_cfg, root: nil)
          path = database_yml_path(root: root)
          return fallback_cfg unless path

          render_target_config(File.read(path), slot: slot, root: root) || fallback_cfg
        rescue StandardError
          fallback_cfg
        end

        def resolve_sqlite_path(db_cfg, root: nil)
          return db_cfg unless DbIsolation.classify_adapter(db_cfg[:adapter]) == :sqlite

          base_dir = if root && !root.to_s.empty?
                       root.to_s
                     else
                       rails_root_path
                     end
          return db_cfg unless base_dir

          db_path = db_cfg[:database].to_s
          return db_cfg if db_path.empty? || db_path == ":memory:" || File.absolute_path?(db_path)

          db_cfg.merge(database: File.expand_path(Support::PathUtils.resolve_in_root(db_path, root: base_dir)))
        end

        def render_target_config(raw, slot:, root: nil)
          prev = ENV.fetch("TEST_ENV_NUMBER", nil)
          begin
            ENV["TEST_ENV_NUMBER"] = slot.zero? ? "" : (slot + 1).to_s
            rendered = ERB.new(raw).result
            parsed = YAML.safe_load(rendered, permitted_classes: [Symbol], aliases: true) || {}
            env_cfg = parsed[ENV["RAILS_ENV"] || "test"]
            return nil unless env_cfg.is_a?(Hash)

            target = select_target_entry(env_cfg)
            return nil unless target

            resolved = expand_url_config(target).transform_keys(&:to_sym)
            resolve_sqlite_path(resolved, root: root)
          ensure
            prev.nil? ? ENV.delete("TEST_ENV_NUMBER") : ENV["TEST_ENV_NUMBER"] = prev
          end
        end

        def select_target_entry(env_cfg)
          return env_cfg if config_entry?(env_cfg)

          active_name = current_config_name
          return env_cfg[active_name] if active_name && config_entry?(env_cfg[active_name])
          return env_cfg["primary"] if config_entry?(env_cfg["primary"])

          env_cfg.values.find { |val| config_entry?(val) }
        end

        def config_entry?(value)
          value.is_a?(Hash) && (value.key?("adapter") || value.key?("url"))
        end

        def expand_url_config(target)
          url = target["url"]
          return target unless url && !url.to_s.empty?

          base = target.except("url").transform_keys(&:to_sym)
          if defined?(::ActiveRecord::DatabaseConfigurations::ConnectionUrlResolver)
            resolved = ::ActiveRecord::DatabaseConfigurations::ConnectionUrlResolver.new(url.to_s).to_hash
            base.merge(resolved.transform_keys(&:to_sym))
          else
            base.merge(url: url.to_s)
          end
        end

        def current_config_name
          return nil unless defined?(::ActiveRecord::Base) && ::ActiveRecord::Base.respond_to?(:connection_db_config)

          ::ActiveRecord::Base.connection_db_config&.name&.to_s
        rescue StandardError
          nil
        end

        def rails_root_path
          return nil unless defined?(::Rails) && ::Rails.respond_to?(:root) && ::Rails.root

          ::Rails.root.to_s
        end

        def rails_configured_database_yml_path
          return nil unless defined?(::Rails) && ::Rails.respond_to?(:application) && ::Rails.application

          paths = ::Rails.application.config.paths["config/database"]
          return nil unless paths

          if paths.respond_to?(:existent)
            paths.existent.first
          elsif paths.respond_to?(:first) && paths.first
            File.expand_path(paths.first.to_s, rails_root_path || Dir.pwd)
          end
        rescue StandardError
          nil
        end

        def build_plan(kind, cfg, worker_count, root: nil)
          slot_configs = {}
          worker_count.times { |slot| slot_configs[slot] = resolve(slot, cfg, root: root) }
          WorkerPlan.new(
            adapter_kind: kind,
            base_config: cfg,
            slot_configs: slot_configs,
            cloned_databases: [],
            sqlite_files: [],
            uses_test_env_number: true
          )
        end

        def missing_worker_databases(kind, slot_configs, base_database:, root: nil)
          dbs = slot_configs.sort.map { |_, cfg| cfg[:database].to_s }.reject(&:empty?)
          return [] if dbs.length <= 1

          base_db = base_database.to_s
          return [] if base_db.empty?

          case kind
          when :sqlite
            missing_sqlite_databases(dbs, base_database: base_db, root: root)
          when :postgresql
            missing_sql_databases(dbs, "SELECT datname FROM pg_database WHERE datname IN (%<list>s)", base_database: base_db)
          when :mysql
            missing_sql_databases(dbs, "SELECT SCHEMA_NAME FROM information_schema.schemata WHERE SCHEMA_NAME IN (%<list>s)", base_database: base_db)
          else
            []
          end
        rescue StandardError
          []
        end

        def missing_sqlite_databases(dbs, base_database:, root: nil)
          return [] if base_database == ":memory:" || dbs.any? { |path| path == ":memory:" }

          resolved_base = Adapters::Sqlite.resolve_path(base_database, root: root)
          return [] unless resolved_base && File.exist?(resolved_base)

          dbs.reject { |path| File.exist?(path) }
        end

        def missing_sql_databases(dbs, query_template, base_database:)
          return [] unless defined?(::ActiveRecord::Base) && ::ActiveRecord::Base.respond_to?(:connection)

          conn = ::ActiveRecord::Base.connection
          return [] unless conn.respond_to?(:select_values) && conn.respond_to?(:quote)

          candidates = (dbs + [base_database]).uniq.reject(&:empty?)
          quoted_list = candidates.map { |name| conn.quote(name) }.join(", ")
          existing = conn.select_values(format(query_template, list: quoted_list)).to_h { |name| [name.to_s, true] }
          return [] unless existing[base_database]

          dbs.reject { |name| existing[name] }
        end
      end
    end
  end
end
