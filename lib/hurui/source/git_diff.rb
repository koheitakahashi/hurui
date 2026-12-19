# frozen_string_literal: true

require "open3"

module Hurui
  module Source
    # Extracts changed Ruby files and their modified line ranges relative to a Git ref.
    # Uses merge-base when available (so PR branches behind `origin/main` only mutate their own changes),
    # forces `a/` and `b/` prefixes (immune to `diff.noprefix`), and includes untracked `.rb` files.
    #
    # @api private
    module GitDiff
      HUNK_RE = /^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/
      DEFAULT_EXCLUDED_PREFIXES = %w[spec/ test/ db/migrate/ db/schema.rb].freeze

      module_function

      # Returns { "app/models/order.rb" => [10..15, 42..42], ... }
      def changed_lines(ref, only_files: nil, root: nil, excluded_prefixes: nil)
        work_dir = root || Dir.pwd
        base_ref = resolve_base_ref(ref, work_dir)
        prefixes = excluded_prefixes || DEFAULT_EXCLUDED_PREFIXES

        cmd = ["git", "diff", "--unified=0", "--no-color", "--src-prefix=a/", "--dst-prefix=b/", base_ref, "--"]
        cmd.concat(only_files) if only_files && !only_files.empty?

        stdout, stderr, status = Open3.capture3(*cmd, chdir: work_dir)
        raise Hurui::GitError, "git diff failed for ref '#{ref}': #{stderr.strip}" unless status.success?

        repo_prefix = relative_repo_prefix(work_dir)
        result = parse_diff(stdout, work_dir: work_dir, repo_prefix: repo_prefix, excluded_prefixes: prefixes)
        merge_untracked_files!(result, only_files: only_files, work_dir: work_dir, excluded_prefixes: prefixes)
        result
      end

      def resolve_base_ref(ref, work_dir)
        out, _err, status = Open3.capture3("git", "merge-base", ref, "HEAD", chdir: work_dir)
        base = out.strip
        status.success? && !base.empty? ? base : ref
      rescue StandardError
        ref
      end

      def relative_repo_prefix(work_dir)
        out, _err, status = Open3.capture3("git", "rev-parse", "--show-prefix", chdir: work_dir)
        status.success? ? out.strip : ""
      rescue StandardError
        ""
      end

      def parse_diff(diff_text, work_dir: Dir.pwd, repo_prefix: "", excluded_prefixes: DEFAULT_EXCLUDED_PREFIXES)
        result = {}
        current_file = nil

        diff_text.each_line do |line|
          if line.start_with?("+++ b/")
            raw_path = line.delete_prefix("+++ b/").chomp
            local_path = strip_repo_prefix(raw_path, repo_prefix)
            current_file = local_path && ruby_source_file?(local_path, excluded_prefixes) ? local_path : nil
          elsif line.start_with?("+++ /dev/null")
            current_file = nil
          elsif current_file && (match = HUNK_RE.match(line))
            start_line = match[1].to_i
            count = match[2] ? match[2].to_i : 1
            next if count.zero?

            (result[current_file] ||= []) << (start_line..(start_line + count - 1))
          end
        end

        result.select { |path, ranges| !ranges.empty? && File.exist?(File.join(work_dir, path)) }
      end

      def merge_untracked_files!(result, only_files:, work_dir:, excluded_prefixes:)
        cmd = ["git", "ls-files", "--others", "--exclude-standard", "--"]
        cmd.concat(only_files) if only_files && !only_files.empty?

        stdout, _stderr, status = Open3.capture3(*cmd, chdir: work_dir)
        return unless status.success?

        stdout.each_line(chomp: true) do |path|
          next if path.empty? || result.key?(path)
          next unless ruby_source_file?(path, excluded_prefixes)

          full = File.join(work_dir, path)
          next unless File.file?(full)

          line_count = File.binread(full).count("\n") + 1
          result[path] = [1..line_count]
        end
      rescue StandardError
        nil
      end

      def strip_repo_prefix(path, repo_prefix)
        return path if repo_prefix.nil? || repo_prefix.empty?
        return nil unless path.start_with?(repo_prefix)

        path.delete_prefix(repo_prefix)
      end

      def ruby_source_file?(path, excluded_prefixes = DEFAULT_EXCLUDED_PREFIXES)
        path.end_with?(".rb") && excluded_prefixes.none? { |prefix| path == prefix || path.start_with?(prefix) }
      end
    end
  end
end
