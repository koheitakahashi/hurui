# frozen_string_literal: true

require "yaml"

module Hurui
  # Loads and validates YAML configuration files (`.hurui.yml` / `config/hurui.yml`).
  #
  # @api public
  class ConfigLoader
    DEFAULT_FILES = %w[.hurui.yml config/hurui.yml].freeze

    KEY_ALIASES = {
      fallback_full_suite: :fallback_to_full_suite,
      verbose: :include_killed,
      target: :targets,
      requires: :require
    }.freeze

    def self.load(explicit_path = nil, root: nil)
      new(root: root).load(explicit_path)
    end

    def initialize(root: nil)
      @root = root
    end

    def load(explicit_path = nil)
      path = resolve_path(explicit_path)
      return {} unless path

      raw = YAML.safe_load_file(path, permitted_classes: [Symbol], aliases: true)
      return {} if raw.nil?

      raise ConfigurationError, "Invalid config in #{path}: expected a YAML mapping (Hash), got #{raw.class}" unless raw.is_a?(Hash)

      normalize_keys(raw, path: path)
    rescue Psych::Exception => error
      raise ConfigurationError, "Invalid YAML in #{path}: #{error.message}"
    end

    private

    def resolve_path(explicit_path)
      if explicit_path
        full = expand_path(explicit_path)
        raise ConfigurationError, "Config file not found: #{explicit_path}" unless File.exist?(full)

        return full
      end

      DEFAULT_FILES.map { |file| expand_path(file) }.find { |file| File.exist?(file) }
    end

    def expand_path(path)
      return path if @root.nil? || File.absolute_path?(path)

      File.join(@root, path)
    end

    def normalize_keys(raw, path:)
      seen_sources = {}
      raw.each_with_object({}) do |(key, value), acc|
        sym = key.to_sym
        canonical = KEY_ALIASES.fetch(sym, sym)
        if seen_sources.key?(canonical)
          raise ConfigurationError,
                "Conflicting keys in #{path}: both '#{seen_sources[canonical]}' and '#{sym}' map to '#{canonical}'"
        end

        seen_sources[canonical] = sym
        acc[canonical] = value
      end
    end
  end
end
