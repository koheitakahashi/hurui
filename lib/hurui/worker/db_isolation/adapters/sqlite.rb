# frozen_string_literal: true

require "fileutils"
require "tmpdir"

module Hurui
  module Worker
    module DbIsolation
      module Adapters
        # SQLite per-worker database isolation via WAL checkpoint + file copy (APFS CoW on macOS).
        #
        # @api private
        module Sqlite
          COW_COPY_THRESHOLD_BYTES = 1_048_576

          module_function

          def resolve_path(db_path, root: nil)
            raw = db_path.to_s
            return nil if raw.empty? || raw == ":memory:"
            return raw if File.absolute_path?(raw) && File.exist?(raw)

            if root && !root.to_s.empty?
              root_candidate = File.expand_path(raw, root.to_s)
              return root_candidate if File.exist?(root_candidate)
            end

            if defined?(::Rails) && ::Rails.respond_to?(:root) && ::Rails.root
              rails_candidate = File.expand_path(raw, ::Rails.root.to_s)
              return rails_candidate if File.exist?(rails_candidate)
            end

            cwd_candidate = File.expand_path(raw)
            File.exist?(cwd_candidate) ? cwd_candidate : nil
          end

          def prepare(cfg, worker_count, token, tmp_dir: nil, root: nil, logger: nil)
            db_path = resolve_path(cfg[:database], root: root)
            return nil unless db_path

            checkpoint_wal(logger)
            DbIsolation.before_fork(logger: logger)

            target_dir = if tmp_dir
                           resolved_tmp = File.expand_path(Support::PathUtils.resolve_in_root(tmp_dir, root: root))
                           FileUtils.mkdir_p(resolved_tmp)
                           resolved_tmp
                         else
                           Dir.mktmpdir("hurui_db_")
                         end

            slot_configs = {}
            sqlite_files = []
            wal_src = "#{db_path}-wal"
            shm_src = "#{db_path}-shm"
            copy_wal = File.exist?(wal_src) && File.size(wal_src).positive?
            completed = false

            begin
              worker_count.times do |slot|
                worker_db = File.join(target_dir, "hurui_#{token}_w#{slot}.sqlite3")
                sqlite_files << worker_db
                fast_copy_file(db_path, worker_db)
                if copy_wal
                  fast_copy_file(wal_src, "#{worker_db}-wal")
                  fast_copy_file(shm_src, "#{worker_db}-shm") if File.exist?(shm_src)
                end
                slot_configs[slot] = cfg.merge(database: worker_db)
              end
              completed = true
            ensure
              cleanup_partial(cfg, sqlite_files, target_dir, tmp_dir) unless completed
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

          def cleanup_partial(cfg, sqlite_files, target_dir, tmp_dir)
            partial = WorkerPlan.new(
              adapter_kind: :sqlite, base_config: cfg, slot_configs: {},
              cloned_databases: [], sqlite_files: sqlite_files, uses_test_env_number: false
            )
            cleanup(partial)
            Dir.rmdir(target_dir) if tmp_dir.nil? && File.basename(target_dir).start_with?("hurui_db_") && Dir.exist?(target_dir) && Dir.empty?(target_dir)
          end

          def apply_worker_pragmas(isolated_clone: false, logger: nil)
            conn = ::ActiveRecord::Base.connection
            conn.execute("PRAGMA synchronous = OFF")
            conn.execute("PRAGMA temp_store = MEMORY")
            conn.execute("PRAGMA journal_mode = MEMORY") if isolated_clone
          rescue StandardError => error
            logger&.debug("SQLite PRAGMA tuning skipped: #{error.class}: #{error.message}")
            nil
          end

          def cleanup(plan)
            dirs = {}
            plan.sqlite_files.each do |path|
              FileUtils.rm_f(path)
              FileUtils.rm_f("#{path}-wal")
              FileUtils.rm_f("#{path}-shm")
              dirs[File.dirname(path)] = true
            end
            dirs.each_key do |dir|
              next unless File.basename(dir).start_with?("hurui_db_") && Dir.exist?(dir) && Dir.empty?(dir)

              Dir.rmdir(dir)
            end
          end

          def checkpoint_wal(logger)
            ::ActiveRecord::Base.connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
          rescue StandardError => error
            logger&.debug("SQLite WAL checkpoint skipped: #{error.class}: #{error.message}")
            nil
          end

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
        end
      end
    end
  end
end
