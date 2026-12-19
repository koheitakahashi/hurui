# frozen_string_literal: true

module Hurui
  module Worker
    module DbIsolation
      module Adapters
        # MySQL (`mysql2` / `trilogy`) pure-SQL schema + seed database cloning.
        #
        # @api private
        module Mysql
          SchemaSnapshot = Data.define(:charset_clause, :base_tables, :views, :table_defs, :table_cols, :non_empty_tables, :view_defs)

          module_function

          def prepare(cfg, worker_count, token, logger: nil)
            source_db = cfg[:database].to_s
            return nil if source_db.empty?

            slot_configs = {}
            cloned = []

            begin
              conn = ::ActiveRecord::Base.connection
              src_q = ident(source_db)
              snapshot = capture_schema(conn, src_q)

              worker_count.times do |slot|
                clone_db = DbIsolation.truncate_db_name("#{source_db}_h_#{token}_w#{slot}", 64)
                clone_single_db(conn, src_q, clone_db, snapshot, cloned)
                slot_configs[slot] = cfg.merge(database: clone_db)
              end
            rescue StandardError => error
              logger&.warn("MySQL worker DB cloning skipped (#{error.message}); falling back to shared DB.")
              partial = WorkerPlan.new(
                adapter_kind: :mysql, base_config: cfg, slot_configs: {},
                cloned_databases: cloned, sqlite_files: [], uses_test_env_number: false
              )
              cleanup(partial, logger: logger)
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

          def cleanup(plan, logger: nil)
            return if plan.cloned_databases.empty?

            DbIsolation.run_with_pool_parallelism(plan.cloned_databases) do |conn, clone_db|
              conn.execute("DROP DATABASE IF EXISTS #{ident(clone_db)}")
            end
          rescue StandardError => error
            logger&.warn("Failed to drop MySQL worker DBs: #{error.message}")
          end

          def extract_charset_clause(create_db_sql)
            charset = create_db_sql[/CHARACTER SET\s+(\w+)/i, 1]
            collate = create_db_sql[/COLLATE\s+(\w+)/i, 1]
            parts = []
            parts << "CHARACTER SET #{charset}" if charset
            parts << "COLLATE #{collate}" if collate
            parts.join(" ")
          end

          def ident(name)
            "`#{name.to_s.gsub("`", "``")}`"
          end

          def capture_schema(conn, src_q)
            db_create_row = conn.select_rows("SHOW CREATE DATABASE #{src_q}").first
            charset_clause = extract_charset_clause(db_create_row&.dig(1).to_s)

            base_tables = []
            views = []
            conn.select_rows("SHOW FULL TABLES FROM #{src_q}").each do |name, table_type|
              table_type.to_s.upcase == "VIEW" ? views << name : base_tables << name
            end

            table_defs, table_cols, non_empty = capture_tables(conn, src_q, base_tables)
            view_defs = capture_views(conn, src_q, views)
            SchemaSnapshot.new(
              charset_clause: charset_clause, base_tables: base_tables, views: views,
              table_defs: table_defs, table_cols: table_cols, non_empty_tables: non_empty, view_defs: view_defs
            )
          end

          def capture_tables(conn, src_q, base_tables)
            table_defs = {}
            table_cols = {}
            non_empty = {}

            base_tables.each do |tbl|
              tbl_q = ident(tbl)
              table_defs[tbl] = conn.select_rows("SHOW CREATE TABLE #{src_q}.#{tbl_q}").first[1]
              has_rows = !conn.select_rows("SELECT 1 FROM #{src_q}.#{tbl_q} LIMIT 1").empty?
              non_empty[tbl] = has_rows
              next unless has_rows

              table_cols[tbl] = conn.select_rows("SHOW COLUMNS FROM #{src_q}.#{tbl_q}").filter_map do |col_row|
                col_row[0] unless col_row[5].to_s.upcase.include?("GENERATED")
              end
            end

            [table_defs, table_cols, non_empty]
          end

          def capture_views(conn, src_q, views)
            views.each_with_object({}) do |vw, acc|
              ddl = conn.select_rows("SHOW CREATE VIEW #{src_q}.#{ident(vw)}").first[1]
              acc[vw] = ddl.sub(/\ACREATE\s+ALGORITHM=\S+\s+DEFINER=\S+\s+SQL\s+SECURITY\s+\S+\s+VIEW/i, "CREATE VIEW")
            end
          end

          def clone_single_db(conn, src_q, clone_db, snapshot, cloned)
            clone_q = ident(clone_db)
            conn.execute("DROP DATABASE IF EXISTS #{clone_q}")
            conn.execute("CREATE DATABASE #{clone_q} #{snapshot.charset_clause}")
            cloned << clone_db

            conn.execute("SET FOREIGN_KEY_CHECKS = 0")
            conn.execute("USE #{clone_q}")

            snapshot.base_tables.each do |tbl|
              conn.execute(snapshot.table_defs[tbl])
              next unless snapshot.non_empty_tables[tbl]

              cols = snapshot.table_cols[tbl]
              next if cols.nil? || cols.empty?

              col_list = cols.map { |col| ident(col) }.join(", ")
              tbl_q = ident(tbl)
              conn.execute("INSERT INTO #{clone_q}.#{tbl_q} (#{col_list}) SELECT #{col_list} FROM #{src_q}.#{tbl_q}")
            end

            snapshot.views.each do |vw|
              conn.execute(snapshot.view_defs[vw].gsub("#{src_q}.", "#{clone_q}."))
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
        end
      end
    end
  end
end
