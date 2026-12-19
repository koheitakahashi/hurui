# frozen_string_literal: true

require "coverage"

module Hurui
  module Integration
    class Rspec < Base
      # Manages Ruby's stdlib `Coverage` lifecycle and per-example line coverage maps.
      # Cooperates cleanly with SimpleCov when Coverage is already running.
      #
      # @api private
      class CoverageTracker
        attr_reader :line_coverage, :instrumented_lines

        def initialize(subject_line_ranges: {}, logger: nil)
          @subject_line_ranges = subject_line_ranges
          @logger = logger
          @line_coverage = Hash.new { |hash, key| hash[key] = Hash.new { |inner, line| inner[line] = [] } }
          @instrumented_lines = Hash.new { |hash, key| hash[key] = {} }
          @coverage_available = false
          @started_coverage = false
          @canonical_path_cache = {}
          @coverage_key_map = {}
          @basename_index = {}
          @indexed_raw_size = -1
        end

        def available?
          @coverage_available
        end

        def start!
          if Coverage.running?
            @coverage_available = true
            @started_coverage = false
          else
            Coverage.start(lines: true)
            @coverage_available = true
            @started_coverage = true
          end
        rescue StandardError => error
          @logger&.debug("Coverage.start failed: #{error.class}: #{error.message}")
          @coverage_available = false
        end

        def suspend!
          return unless @started_coverage && Coverage.respond_to?(:suspend) && Coverage.running?

          Coverage.suspend
        rescue StandardError => error
          @logger&.debug("Coverage.suspend failed: #{error.class}: #{error.message}")
          nil
        end

        def snapshot(abs_targets)
          return nil unless @coverage_available

          raw = Coverage.peek_result
          snap = {}
          abs_targets.each do |path|
            key = resolve_coverage_key(raw, path)
            entry = key ? raw[key] : nil
            lines = entry.is_a?(Hash) ? entry[:lines] : entry
            snap[path] = lines&.dup
          end
          snap
        rescue StandardError => error
          @logger&.debug("Coverage.peek_result failed: #{error.class}: #{error.message}")
          nil
        end

        def record_diff(example_idx, abs_targets, before_snap, after_snap)
          return unless before_snap && after_snap

          abs_targets.each do |path|
            after = after_snap[path]
            next unless after

            before = before_snap[path]
            file_map = @line_coverage[path]
            inst_map = @instrumented_lines[path]
            record_line_diff(example_idx, before, after, file_map, inst_map)
          end
        end

        def covering_examples_for(mutation, allowed_set, file_path: mutation.file_path)
          return [] unless @coverage_available

          abs_file = canonical_path(file_path)
          file_map = @line_coverage[abs_file]
          found = file_map.empty? ? {} : collect_direct_lines(file_map, mutation.line..mutation.end_line, allowed_set)
          collect_fallback_lines(found, abs_file, file_map, mutation, allowed_set) if found.empty?

          found.keys
        end

        def export_state
          plain_cov = {}
          @line_coverage.each { |file, map| plain_cov[file] = {}.merge(map) }
          plain_inst = {}
          @instrumented_lines.each { |file, map| plain_inst[file] = {}.merge(map) }
          {
            line_coverage: plain_cov,
            instrumented_lines: plain_inst,
            coverage_available: @coverage_available
          }
        end

        def import_state!(state)
          @coverage_available = state[:coverage_available]

          @line_coverage = Hash.new { |hash, key| hash[key] = Hash.new { |inner, line| inner[line] = [] } }
          state[:line_coverage].each do |file, lines_map|
            lines_map.each { |ln, idxs| @line_coverage[file][ln] = idxs }
          end

          @instrumented_lines = Hash.new { |hash, key| hash[key] = {} }
          state[:instrumented_lines].each do |file, inst_map|
            @instrumented_lines[file] = inst_map
          end
        end

        def canonical_path(path)
          @canonical_path_cache[path] ||= begin
            File.realpath(path)
          rescue StandardError
            File.expand_path(path)
          end
        end

        private

        def record_line_diff(example_idx, before_lines, after_lines, file_map, inst_map)
          return unless after_lines

          after_lines.each_with_index do |count, idx|
            next if count.nil?

            inst_map[idx + 1] = true
            next if count <= 0

            prev = before_lines ? (before_lines[idx] || 0) : 0
            file_map[idx + 1] << example_idx if count > prev
          end
        end

        def collect_direct_lines(file_map, range, allowed_set)
          found = {}
          range.each do |ln|
            idxs = file_map[ln]
            next unless idxs

            idxs.each { |idx| found[idx] = true if allowed_set[idx] }
          end
          found
        end

        def collect_fallback_lines(found, abs_file, file_map, mutation, allowed_set)
          subj_range = @subject_line_ranges[[mutation.file_path, mutation.subject_name]] || @subject_line_ranges[mutation.subject_name]
          return unless subj_range

          if subj_range.begin == subj_range.end
            allowed_set.each_key { |idx| found[idx] = true }
            return
          end

          return collect_subject_range(found, file_map, subj_range, allowed_set) if mutation.line == subj_range.begin

          collect_preceding_instrumented_line(found, @instrumented_lines[abs_file], file_map, mutation, subj_range.begin, allowed_set)
        end

        def collect_subject_range(found, file_map, subj_range, allowed_set)
          subj_range.each do |ln|
            file_map[ln]&.each { |idx| found[idx] = true if allowed_set[idx] }
          end
        end

        def collect_preceding_instrumented_line(found, inst, file_map, mutation, min_line, allowed_set)
          return if (mutation.line..mutation.end_line).any? { |ln| inst[ln] }

          ln = mutation.line - 1
          while ln >= min_line
            if inst[ln]
              file_map[ln]&.each { |idx| found[idx] = true if allowed_set[idx] }
              break
            end
            ln -= 1
          end
        end

        def resolve_coverage_key(raw, abs_path)
          cached = @coverage_key_map[abs_path]
          return cached if cached && raw.key?(cached)

          if raw.key?(abs_path)
            @coverage_key_map[abs_path] = abs_path
            return abs_path
          end

          refresh_basename_index(raw) if raw.size != @indexed_raw_size
          candidates = @basename_index[File.basename(abs_path)]
          return nil unless candidates

          found = candidates.find { |key| canonical_path(key) == abs_path }
          @coverage_key_map[abs_path] = found if found
          found
        end

        def refresh_basename_index(raw)
          index = Hash.new { |hash, key| hash[key] = [] }
          raw.each_key { |key| index[File.basename(key)] << key }
          @basename_index = index
          @indexed_raw_size = raw.size
        end
      end
    end
  end
end
