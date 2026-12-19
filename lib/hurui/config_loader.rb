# frozen_string_literal: true

require "yaml"

module Hurui
  # Loads and parses structured YAML configuration files (`.hurui.yml` / `config/hurui.yml`).
  #
  # @api public
  class ConfigLoader
    DEFAULT_FILES = %w[.hurui.yml config/hurui.yml].freeze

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

      symbolize_top_and_sections(raw, path: path)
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

    def symbolize_top_and_sections(raw, path:)
      raw.each_with_object({}) do |(key, value), acc|
        sym = coerce_key(key, path: path)
        acc[sym] = if Config::SECTION_KEYS.include?(sym) && value.is_a?(Hash)
                     symbolize_hash_keys(value, path: path)
                   else
                     value
                   end
      end
    end

    def symbolize_hash_keys(hash, path:)
      hash.each_with_object({}) do |(key, value), acc|
        acc[coerce_key(key, path: path)] = value
      end
    end

    def coerce_key(key, path:)
      return key if key.is_a?(Symbol)
      return key.to_sym if key.is_a?(String) && !key.empty?

      raise ConfigurationError, "Invalid configuration key '#{key.inspect}' in #{path}: expected a String or Symbol"
    end
  end
end
