# frozen_string_literal: true

module Hurui
  # Resolves RSpec files for a given Ruby source file.
  # Priority:
  #   1. Explicit `--spec` / `--spec-dir` files
  #   2. `.hurui.yml` `spec_mappings`
  #   3. Conventional path mirroring (controller->request, 1:1 mirror, grouped dir, parent fallback)
  #   4. Full spec suite when `--fallback-full-suite` is enabled
  class SpecResolver
    STRIP_PREFIXES = %w[app/ lib/].freeze
    SPEC_ROOTS = %w[spec spec/unit spec/lib].freeze

    def initialize(config)
      @config = config
      @explicit_specs = expand_explicit_specs(config.spec_files)
      @cache = {}
    end

    def resolve(source_path)
      return @explicit_specs unless @explicit_specs.empty?

      norm = normalize(source_path)
      return @cache[norm] if @cache.key?(norm)

      @cache[norm] = compute(norm)
    end

    private

    def expand_explicit_specs(entries)
      files = entries.flat_map do |entry|
        if File.directory?(entry)
          Dir.glob(File.join(entry, "**", "*_spec.rb")).sort
        else
          [entry]
        end
      end
      apply_pattern(files.uniq.select { |f| File.exist?(f) })
    end

    def compute(norm)
      # 1. Explicit mapping from .hurui.yml
      if (mapped = @config.spec_mappings[norm])
        existing = apply_pattern(mapped.select { |f| File.exist?(f) })
        return existing unless existing.empty?
      end

      # 2. Dedicated 1:1 mirror (plus controller -> request spec)
      stripped = strip_prefix(norm)
      candidates = primary_candidates(stripped)
      dedicated = apply_pattern(candidates).find { |f| File.exist?(f) }
      return [dedicated] if dedicated

      # 3. Grouped spec directory: app/models/order.rb -> spec/models/order/**/*_spec.rb
      grouped = resolve_grouped_dir(stripped)
      return grouped unless grouped.empty?

      # 4. Parent directory mirror: app/models/order/item.rb -> spec/models/order_spec.rb
      parent = resolve_parent_spec(stripped)
      return [parent] if parent

      # 5. Full suite fallback (opt-in)
      if @config.fallback_to_full_suite?
        all = apply_pattern(Dir.glob("spec/**/*_spec.rb").sort)
        return all unless all.empty?
      end

      []
    end

    def strip_prefix(path)
      prefix = STRIP_PREFIXES.find { |p| path.start_with?(p) }
      prefix ? path.delete_prefix(prefix) : path
    end

    def primary_candidates(stripped)
      spec_rel = stripped.sub(/\.rb\z/, "_spec.rb")
      list = []

      # Rails controller -> request spec
      if stripped.start_with?("controllers/") && stripped.end_with?("_controller.rb")
        req = stripped.delete_prefix("controllers/").sub(/_controller\.rb\z/, "_spec.rb")
        list << "spec/requests/#{req}"
      end

      variants = mirror_variants(spec_rel)
      variants.each do |variant|
        SPEC_ROOTS.each { |root| list << "#{root}/#{variant}" }
      end

      list.uniq
    end

    def mirror_variants(spec_rel)
      parts = spec_rel.split("/")
      variants = [spec_rel]
      variants << parts[1..].join("/") if parts.length > 1
      variants << parts.last if parts.length > 2
      variants.uniq
    end

    def resolve_grouped_dir(stripped)
      stem = stripped.sub(/\.rb\z/, "")
      parts = stem.split("/")
      dir_variants = [stem]
      dir_variants << parts[1..].join("/") if parts.length > 1

      dir_variants.each do |v|
        SPEC_ROOTS.each do |root|
          dir = "#{root}/#{v}"
          next unless File.directory?(dir)

          files = apply_pattern(Dir.glob(File.join(dir, "**", "*_spec.rb")).sort)
          return files unless files.empty?
        end
      end

      []
    end

    def resolve_parent_spec(stripped)
      dir = File.dirname(stripped)
      while dir && dir != "." && dir != "/"
        candidate_spec = "#{dir}_spec.rb"
        SPEC_ROOTS.each do |root|
          path = "#{root}/#{candidate_spec}"
          next unless File.exist?(path)
          return path if matches_pattern?(path)
        end
        parent = File.dirname(dir)
        break if parent == dir

        dir = parent
      end
      nil
    end

    def apply_pattern(files)
      return files unless @config.spec_pattern

      files.select { |f| matches_pattern?(f) }
    end

    def matches_pattern?(path)
      return true unless @config.spec_pattern

      File.fnmatch?(@config.spec_pattern, path, File::FNM_PATHNAME | File::FNM_EXTGLOB)
    end

    def normalize(path)
      path.to_s.delete_prefix("./")
    end
  end
end
