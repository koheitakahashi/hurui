# frozen_string_literal: true

module Hurui
  # Loads user plugin files or gems declared via `require:` or `-r/--require`
  # before configuration validation runs.
  #
  # @api public
  module PluginLoader
    module_function

    def load!(entries, root: nil)
      return if entries.nil?
      raise ConfigurationError, "Invalid require '#{entries.inspect}': expected an Array" unless entries.is_a?(Array)

      entries.each do |entry|
        load_single!(entry, root: root)
      end
    end

    def load_single!(entry, root: nil)
      raise ConfigurationError, "Invalid require entry '#{entry.inspect}': expected a non-empty String" unless entry.is_a?(String) && !entry.empty?

      local_candidate = Support::PathUtils.resolve_in_root(entry, root: root)
      local_rb = local_candidate.end_with?(".rb") ? local_candidate : "#{local_candidate}.rb"
      if File.file?(local_candidate)
        Kernel.require(canonical_path(local_candidate))
      elsif File.file?(local_rb)
        Kernel.require(canonical_path(local_rb))
      else
        Kernel.require(entry)
      end
    rescue LoadError, SyntaxError => error
      raise ConfigurationError, "Failed to require plugin '#{entry}': #{error.message}"
    end

    def canonical_path(path)
      File.realpath(path)
    rescue StandardError
      File.expand_path(path)
    end
  end
end
