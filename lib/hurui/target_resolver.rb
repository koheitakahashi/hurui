# frozen_string_literal: true

module Hurui
  # Resolves target Ruby source files, line ranges, `--since` Git diffs, and `--exclude` filters.
  # Keeps filesystem and Git I/O cleanly separated from {Hurui::Config}.
  #
  # @api public
  class TargetResolver
    LINE_RANGE_RE = /\A(.+\.rb):(\d+)(?:-(\d*))?\z/

    Result = Data.define(:target_files, :line_ranges)

    def self.resolve(entries:, line_ranges: {}, since: nil, exclude: [], root: nil)
      new(root: root).resolve(
        entries: entries,
        line_ranges: line_ranges,
        since: since,
        exclude: exclude
      )
    end

    def self.excluded_path?(path, exclude_patterns)
      return false if exclude_patterns.empty?

      normalized = Support::PathUtils.normalize(path.to_s)
      exclude_patterns.any? do |pattern|
        File.fnmatch?(pattern, normalized, File::FNM_PATHNAME | File::FNM_EXTGLOB) ||
          normalized.start_with?("#{pattern.chomp("/")}/")
      end
    end

    def self.subject_matches_any?(subject, targets)
      return true if targets.empty?

      targets.any? { |expr| subject_matches?(subject, expr) }
    end

    def self.subject_matches?(subject, expr)
      if expr.start_with?("source:")
        File.fnmatch?(expr.delete_prefix("source:"), subject.file_path, File::FNM_PATHNAME | File::FNM_EXTGLOB)
      elsif expr.end_with?("*")
        prefix = expr.delete_suffix("*")
        subject.name.start_with?(prefix) || subject.namespace.start_with?(prefix)
      elsif expr.end_with?("#")
        !subject.singleton? && subject.namespace == expr.delete_suffix("#")
      elsif expr.end_with?(".")
        subject.singleton? && subject.namespace == expr.delete_suffix(".")
      elsif expr.include?("#") || expr.include?(".")
        subject.name == expr
      else
        subject.namespace == expr || subject.name.start_with?("#{expr}#", "#{expr}.")
      end
    end

    def initialize(root: nil)
      @root = root
    end

    def resolve(entries:, line_ranges: {}, since: nil, exclude: [])
      files, parsed_ranges = parse_entries(entries)
      merged_ranges = merge_line_ranges(line_ranges || {}, parsed_ranges)

      if since
        only = files.empty? ? nil : files
        diff = Source::GitDiff.changed_lines(since, only_files: only, root: @root)
        files = diff.keys.sort
        merged_ranges = merge_line_ranges(merged_ranges, diff)
      end

      unless exclude.empty?
        files = files.reject { |path| excluded_path?(path, exclude) }
        merged_ranges = merged_ranges.reject { |path, _| excluded_path?(path, exclude) }
      end

      Result.new(target_files: files, line_ranges: merged_ranges)
    end

    def excluded_path?(path, exclude_patterns)
      self.class.excluded_path?(path, exclude_patterns)
    end

    private

    def parse_entries(entries)
      files = []
      ranges = {}

      Array(entries).each do |entry|
        str = entry.to_s
        if (match = str.match(LINE_RANGE_RE))
          path = normalize_path(match[1])
          range = build_line_range(match[2].to_i, match[3])
          files << path
          (ranges[path] ||= []) << range
        else
          append_path_or_dir(files, normalize_path(str))
        end
      end

      [files.uniq, ranges]
    end

    def build_line_range(start_line, end_str)
      end_line = if end_str.nil?
                   start_line
                 elsif end_str.empty?
                   Float::INFINITY
                 else
                   end_str.to_i
                 end
      start_line..end_line
    end

    def append_path_or_dir(files, path)
      full_path = resolve_in_root(path)
      if File.directory?(full_path)
        Dir.glob(File.join(full_path, "**", "*.rb")).each do |found|
          files << relative_to_root(found)
        end
      else
        files << path
      end
    end

    def resolve_in_root(path) = Support::PathUtils.resolve_in_root(path, root: @root)
    def relative_to_root(path) = Support::PathUtils.relative_to_root(path, root: @root)

    def merge_line_ranges(base, extra)
      merged = base.transform_keys { |key| normalize_path(key) }
      extra.each do |key, val|
        merged[key] = (merged[key] || []) + val
      end
      merged
    end

    def normalize_path(path) = Support::PathUtils.normalize(path)
  end
end
