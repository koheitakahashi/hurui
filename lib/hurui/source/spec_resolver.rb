# frozen_string_literal: true

module Hurui
  module Source
    # Resolves RSpec files for a given Ruby source file.
    # Priority:
    #   1. Explicit `--spec` / `--spec-dir` files
    #   2. `.hurui.yml` `specs.mappings` (exact paths, globs, or directories)
    #   3. Conventional path mirroring (controller->request, 1:1 mirror, grouped dir, parent fallback)
    #   4. Full spec suite when `--fallback-full-suite` is enabled
    #
    # @api private
    class SpecResolver
      STRIP_PREFIXES = %w[app/ lib/].freeze
      SPEC_ROOTS = %w[spec spec/unit spec/lib].freeze

      def initialize(config)
        @config = config
        @root = config.root
        @explicit_specs = expand_entries(config.spec_files)
        @cache = {}
      end

      def resolve(source_path)
        return @explicit_specs unless @explicit_specs.empty?

        norm = normalize(source_path)
        return @cache[norm] if @cache.key?(norm)

        @cache[norm] = compute(norm)
      end

      private

      def expand_entries(entries)
        files = Array(entries).flat_map do |entry|
          full = resolve_in_root(entry)
          if File.directory?(full)
            Dir.glob(File.join(full, "**", "*_spec.rb")).map { |file| relative_to_root(file) }
          elsif entry.include?("*") || entry.include?("?") || entry.include?("[")
            Dir.glob(full).select { |file| File.file?(file) }.map { |file| relative_to_root(file) }
          else
            [entry]
          end
        end
        apply_pattern(files.uniq.select { |file| File.exist?(resolve_in_root(file)) })
      end

      def compute(norm)
        mapped = resolve_mapped_specs(norm)
        return mapped unless mapped.empty?

        stripped = strip_prefix(norm)
        direct = resolve_direct_and_grouped(stripped)
        return direct unless direct.empty?

        parent = resolve_parent_spec(stripped)
        return [parent] if parent

        resolve_full_suite_fallback
      end

      def resolve_mapped_specs(norm)
        matched = []
        @config.specs.mappings.each do |pattern, targets|
          next unless mapping_matches?(pattern, norm)

          matched.concat(expand_entries(targets))
        end
        matched.uniq
      end

      def mapping_matches?(pattern, norm)
        return true if pattern == norm
        return true if norm.start_with?("#{pattern.chomp("/")}/")

        File.fnmatch?(pattern, norm, File::FNM_PATHNAME | File::FNM_EXTGLOB)
      end

      def resolve_direct_and_grouped(stripped)
        candidates = primary_candidates(stripped)
        direct = apply_pattern(candidates).select { |file| File.exist?(resolve_in_root(file)) }
        grouped = resolve_grouped_dir(stripped)
        (direct + grouped).uniq
      end

      def resolve_full_suite_fallback
        return [] unless @config.specs.fallback_full_suite?

        pattern = resolve_in_root("spec/**/*_spec.rb")
        all = Dir.glob(pattern).map { |file| relative_to_root(file) }
        apply_pattern(all)
      end

      def strip_prefix(path)
        prefix = STRIP_PREFIXES.find { |pref| path.start_with?(pref) }
        prefix ? path.delete_prefix(prefix) : path
      end

      def primary_candidates(stripped)
        spec_rel = stripped.sub(/\.rb\z/, "_spec.rb")
        list = []

        if stripped.start_with?("controllers/") && stripped.end_with?("_controller.rb")
          req = stripped.delete_prefix("controllers/").sub(/_controller\.rb\z/, "_spec.rb")
          list << "spec/requests/#{req}"
        end

        mirror_variants(spec_rel).each do |variant|
          SPEC_ROOTS.each { |root| list << "#{root}/#{variant}" }
        end

        list.uniq
      end

      # Drop only the leading namespace folder (e.g. `lib/my_gem/services/billing.rb` ->
      # `spec/services/billing_spec.rb`), avoiding false matches on generic basenames.
      def mirror_variants(spec_rel)
        parts = spec_rel.split("/")
        variants = [spec_rel]
        variants << parts[1..].join("/") if parts.length > 1
        variants.uniq
      end

      def resolve_grouped_dir(stripped)
        stem = stripped.sub(/\.rb\z/, "")
        parts = stem.split("/")
        dir_variants = [stem]
        dir_variants << parts[1..].join("/") if parts.length > 1

        found = []
        dir_variants.each do |variant|
          SPEC_ROOTS.each do |root|
            dir = resolve_in_root("#{root}/#{variant}")
            next unless File.directory?(dir)

            files = Dir.glob(File.join(dir, "**", "*_spec.rb")).map { |file| relative_to_root(file) }
            found.concat(apply_pattern(files))
          end
        end

        found.uniq
      end

      def resolve_parent_spec(stripped)
        dir = File.dirname(stripped)
        while dir && dir != "." && dir != "/"
          candidate_spec = "#{dir}_spec.rb"
          SPEC_ROOTS.each do |root|
            path = "#{root}/#{candidate_spec}"
            next unless File.exist?(resolve_in_root(path))
            return path if matches_pattern?(path)
          end
          parent = File.dirname(dir)
          break if parent == dir

          dir = parent
        end
        nil
      end

      def apply_pattern(files)
        return files unless @config.specs.pattern

        files.select { |file| matches_pattern?(file) }
      end

      def matches_pattern?(path)
        return true unless @config.specs.pattern

        File.fnmatch?(@config.specs.pattern, path, File::FNM_PATHNAME | File::FNM_EXTGLOB)
      end

      def resolve_in_root(path) = Support::PathUtils.resolve_in_root(path, root: @root)
      def relative_to_root(path) = Support::PathUtils.relative_to_root(path, root: @root)
      def normalize(path) = Support::PathUtils.normalize(path)
    end
  end
end
