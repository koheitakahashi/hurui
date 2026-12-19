# frozen_string_literal: true

module Hurui
  class Config
    # Strict type coercion and validation helpers for {Hurui::Config}.
    #
    # @api private
    module Coercion
      private

      def parse_float(value, key:)
        raise ConfigurationError, "Invalid #{key} '#{value.inspect}': expected a finite number" if [true, false, nil].include?(value)

        num = Float(value)
        raise ConfigurationError, "Invalid #{key} '#{value.inspect}': expected a finite number" unless num.finite?

        num
      rescue ArgumentError, TypeError
        raise ConfigurationError, "Invalid #{key} '#{value.inspect}': expected a finite number"
      end

      def parse_integer(value, key:)
        return value if value.is_a?(Integer)
        raise ConfigurationError, "Invalid #{key} '#{value.inspect}': expected an integer" unless value.is_a?(String)

        Integer(value, 10)
      rescue ArgumentError, TypeError
        raise ConfigurationError, "Invalid #{key} '#{value.inspect}': expected an integer"
      end

      def parse_symbol(value, key:)
        return value if value.is_a?(Symbol) && !value.empty?
        return value.to_sym if value.is_a?(String) && !value.empty?

        raise ConfigurationError, "Invalid #{key} '#{value.inspect}': expected a String or Symbol"
      end

      def parse_symbol_list(value, key:)
        raise ConfigurationError, "Invalid #{key} '#{value.inspect}': expected an Array" unless value.is_a?(Array)

        value.map { |item| parse_symbol(item, key: key) }.uniq.freeze
      end

      def parse_boolean(value, key:)
        return value if [true, false].include?(value)

        raise ConfigurationError, "Invalid #{key} '#{value.inspect}': expected true or false"
      end

      def parse_color(value)
        return value if [true, false, :auto].include?(value)
        return :auto if value == "auto"

        raise ConfigurationError, "Invalid color '#{value.inspect}': expected true, false, or :auto"
      end

      def parse_optional_string(value, key:)
        return nil if value.nil?
        return value.freeze if value.is_a?(String) && !value.empty?

        raise ConfigurationError, "Invalid #{key} '#{value.inspect}': expected a non-empty String or nil"
      end

      def parse_preload(value)
        return nil if value.nil?
        return false if value == false
        return value.freeze if value.is_a?(String) && !value.empty?

        raise ConfigurationError, "Invalid specs.preload '#{value.inspect}': expected a String path, false, or nil"
      end

      def freeze_string_list(values, key:)
        raise ConfigurationError, "Invalid #{key} '#{values.inspect}': expected an Array" unless values.is_a?(Array)

        values.map do |item|
          raise ConfigurationError, "Invalid #{key} entry '#{item.inspect}': expected a String" unless item.is_a?(String)

          normalize_path(item).freeze
        end.reject(&:empty?).uniq.freeze
      end

      def normalize_line_ranges(raw)
        return {}.freeze if raw.nil?
        raise ConfigurationError, "Invalid line_ranges: expected a Hash, got #{raw.class}" unless raw.is_a?(Hash)

        raw.each_with_object({}) do |(key, val), acc|
          ranges = val.is_a?(Range) ? [val] : val
          raise ConfigurationError, "Invalid line_ranges for '#{key}': expected Range or Array of Ranges" unless ranges.is_a?(Array) && ranges.all?(Range)

          acc[normalize_path(key.to_s).freeze] = ranges.dup.freeze
        end.freeze
      end

      def normalize_mappings(raw)
        raise ConfigurationError, "Invalid specs.mappings: expected a Hash, got #{raw.class}" unless raw.is_a?(Hash)

        raw.each_with_object({}) do |(key, val), acc|
          targets = val.is_a?(String) ? [val] : val
          raise ConfigurationError, "Invalid specs.mappings for '#{key}': expected String or Array of Strings" unless targets.is_a?(Array) && targets.all?(String)

          acc[normalize_path(key.to_s).freeze] = targets.map { |path| normalize_path(path).freeze }.freeze
        end.freeze
      end

      def parse_formats(raw, output_override: nil)
        entries = raw.is_a?(Array) ? raw.map { |entry| parse_output_target(entry) } : [parse_output_target(raw)]
        raise ConfigurationError, "Invalid reporting.format: cannot be empty" if entries.empty?

        apply_output_override(entries, output_override).freeze
      end

      def apply_output_override(entries, output_override)
        return entries if output_override.nil?

        out_path = parse_optional_string(output_override, key: :output)
        raise ConfigurationError, "Cannot combine --output with multiple formats or inline FMT:FILE output" if entries.length > 1 || !entries.first.output.nil?

        [Config::OutputTarget.new(format: entries.first.format, output: out_path)]
      end

      def parse_output_target(entry)
        case entry
        when Config::OutputTarget
          fmt = parse_symbol(entry.format, key: :"reporting.format")
          out = parse_optional_string(entry.output, key: :"reporting.output")
          Config::OutputTarget.new(format: fmt, output: out)
        when Hash
          parse_output_target_hash(entry)
        when String, Symbol
          parse_format_spec_string(entry.to_s)
        else
          raise ConfigurationError, "Invalid reporting.format entry '#{entry.inspect}'"
        end
      end

      def parse_output_target_hash(entry)
        normalized = entry.transform_keys do |key|
          raise ConfigurationError, "Invalid reporting.format key '#{key.inspect}'" unless key.is_a?(String) || key.is_a?(Symbol)

          key.to_sym
        end
        unknown = normalized.keys - %i[format output]
        raise ConfigurationError, "Unknown key(s) in reporting.format entry: #{unknown.join(", ")}" unless unknown.empty?

        fmt = parse_symbol(normalized[:format], key: :"reporting.format")
        out = parse_optional_string(normalized[:output], key: :"reporting.output")
        Config::OutputTarget.new(format: fmt, output: out)
      end

      def parse_format_spec_string(spec)
        fmt_str, out_str = spec.split(":", 2)
        fmt = parse_symbol(fmt_str, key: :"reporting.format")
        out = out_str.nil? || out_str.empty? ? nil : out_str.freeze
        Config::OutputTarget.new(format: fmt, output: out)
      end

      def normalize_path(path)
        Support::PathUtils.normalize(path)
      end

      def match_single_target?(subject, expr)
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

      # Class-level merging and key-validation helpers for {Hurui::Config}.
      module ClassMethods
        def validate_option_keys!(opts, source: "options", allowed: Config::KNOWN_KEYS)
          keys = opts.keys.map do |key|
            raise ConfigurationError, "Invalid configuration key '#{key.inspect}' in #{source}: expected a String or Symbol" unless key.is_a?(String) || key.is_a?(Symbol)

            key.to_sym
          end
          unknown = keys - allowed
          return if unknown.empty?

          raise ConfigurationError, "Unknown configuration key(s) in #{source}: #{unknown.join(", ")}"
        end

        def validate_pre_plugin_options!(merged)
          if !merged[:root].nil? && !(merged[:root].is_a?(String) && !merged[:root].empty?)
            raise ConfigurationError, "Invalid root '#{merged[:root].inspect}': expected a non-empty String or nil"
          end
          return if merged[:require].nil?

          raise ConfigurationError, "Invalid require '#{merged[:require].inspect}': expected an Array" unless merged[:require].is_a?(Array)

          merged[:require].each do |entry|
            raise ConfigurationError, "Invalid require entry '#{entry.inspect}': expected a non-empty String" unless entry.is_a?(String) && !entry.empty?
          end
        end

        def merge_option_hashes(file_opts, cli_opts)
          merged = deep_copy_opts(file_opts)
          cli_opts.each do |raw_key, val|
            key = raw_key.to_sym
            merged[key] = merge_top_level_value(key, merged[key], val)
          end
          merged
        end

        def merge_top_level_value(key, base_val, override_val)
          if Config::SECTION_KEYS.include?(key) && override_val.is_a?(Hash)
            merge_section(key, base_val, override_val)
          elsif Config::ADDITIVE_TOP_KEYS.include?(key)
            merge_additive_array(key, base_val, override_val)
          else
            override_val
          end
        end

        def merge_additive_array(key, base_val, override_val)
          raise ConfigurationError, "Invalid #{key} '#{base_val.inspect}': expected an Array" unless base_val.nil? || base_val.is_a?(Array)
          raise ConfigurationError, "Invalid #{key} '#{override_val.inspect}': expected an Array" unless override_val.nil? || override_val.is_a?(Array)

          return override_val if base_val.nil? || base_val.empty?
          return base_val if override_val.nil? || override_val.empty?

          (base_val + override_val).uniq
        end

        def symbolize_hash_keys(hash, source:)
          hash.each_with_object({}) do |(key, val), acc|
            raise ConfigurationError, "Invalid configuration key '#{key.inspect}' in #{source}: expected a String or Symbol" unless key.is_a?(String) || key.is_a?(Symbol)

            acc[key.to_sym] = val
          end
        end

        def deep_copy_opts(opts)
          opts.each_with_object({}) do |(key, val), acc|
            raise ConfigurationError, "Invalid configuration key '#{key.inspect}' in options: expected a String or Symbol" unless key.is_a?(String) || key.is_a?(Symbol)

            sym = key.to_sym
            acc[sym] = if Config::SECTION_KEYS.include?(sym) && val.is_a?(Hash)
                         symbolize_hash_keys(val, source: sym)
                       elsif val.is_a?(Hash)
                         val.dup
                       else
                         val
                       end
          end
        end

        def merge_section(section, base_val, override_val)
          raise ConfigurationError, "Invalid #{section} section: expected a Hash, got #{base_val.class}" unless base_val.nil? || base_val.is_a?(Hash)

          base = base_val ? symbolize_hash_keys(base_val, source: section) : {}
          additive = Config::ADDITIVE_SECTION_KEYS.fetch(section, [])
          symbolize_hash_keys(override_val, source: section).each do |key, val|
            base[key] = additive.include?(key) ? merge_additive_array(:"#{section}.#{key}", base[key], val) : val
          end
          base
        end
      end
    end
  end
end
