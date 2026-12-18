# frozen_string_literal: true

require "open3"

module Hurui
  # Extracts changed Ruby files and their modified line ranges relative to a Git ref.
  module GitDiff
    HUNK_RE = /^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/

    module_function

    # Returns { "app/models/order.rb" => [10..15, 42..42], ... }
    def changed_lines(ref, only_files: nil)
      cmd = ["git", "diff", "--unified=0", "--no-color", ref, "--"]
      cmd.concat(only_files) if only_files && !only_files.empty?

      stdout, stderr, status = Open3.capture3(*cmd)
      unless status.success?
        raise Hurui::Error, "git diff failed for ref '#{ref}': #{stderr.strip}"
      end

      parse_diff(stdout)
    end

    def parse_diff(diff_text)
      result = {}
      current_file = nil

      diff_text.each_line do |line|
        if line.start_with?("+++ b/")
          path = line.delete_prefix("+++ b/").chomp
          current_file = ruby_source_file?(path) ? path : nil
        elsif line.start_with?("+++ /dev/null")
          current_file = nil
        elsif current_file && (m = HUNK_RE.match(line))
          start_line = m[1].to_i
          count = m[2] ? m[2].to_i : 1
          next if count == 0

          (result[current_file] ||= []) << (start_line..(start_line + count - 1))
        end
      end

      result.select { |path, ranges| !ranges.empty? && File.exist?(path) }
    end

    def ruby_source_file?(path)
      path.end_with?(".rb") && !path.start_with?("spec/", "test/", "db/migrate/")
    end
  end
end
