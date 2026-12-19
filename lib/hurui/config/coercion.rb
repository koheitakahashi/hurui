# frozen_string_literal: true

module Hurui
  class Config
    # Strict type coercion and validation helpers for {Hurui::Config}.
    #
    # @api private
    module Coercion
      private

      def parse_float(value, key:)
        raise ConfigurationError, "Invalid #{key} '#{value.inspect}': expected a finite number" if [true, false].include?(value)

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
        return value if value.is_a?(Symbol)
        return value.to_sym if value.is_a?(String) && !value.empty?

        raise ConfigurationError, "Invalid #{key} '#{value.inspect}': expected a String or Symbol"
      end

      def parse_symbol_list(value, key:)
        Array(value).map { |item| parse_symbol(item, key: key) }.uniq.freeze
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

      def freeze_string_list(values)
        Array(values).map { |path| normalize_path(path.to_s).freeze }.reject(&:empty?).uniq.freeze
      end

      def normalize_line_ranges(raw)
        return {}.freeze if raw.nil?
        raise ConfigurationError, "Invalid line_ranges: expected a Hash, got #{raw.class}" unless raw.is_a?(Hash)

        raw.each_with_object({}) do |(key, val), acc|
          acc[normalize_path(key.to_s).freeze] = Array(val).freeze
        end.freeze
      end

      def normalize_mappings(raw)
        return {}.freeze if raw.nil?
        raise ConfigurationError, "Invalid spec_mappings: expected a Hash, got #{raw.class}" unless raw.is_a?(Hash)

        raw.each_with_object({}) do |(key, val), acc|
          acc[normalize_path(key.to_s).freeze] = Array(val).map { |path| normalize_path(path.to_s).freeze }.freeze
        end.freeze
      end

      def parse_formats(raw)
        return nil if raw.nil?

        entries = Array(raw).map { |entry| parse_output_target(entry) }
        entries.empty? ? nil : entries.freeze
      end

      def parse_output_target(entry)
        return entry if entry.is_a?(Config::OutputTarget)

        case entry
        when Hash
          fmt = parse_symbol(entry[:format] || entry["format"], key: :formats)
          out = entry[:output] || entry["output"]
          Config::OutputTarget.new(format: fmt, output: out&.to_s&.freeze)
        when String, Symbol
          parse_format_spec_string(entry.to_s)
        else
          raise ConfigurationError, "Invalid formats entry '#{entry.inspect}'"
        end
      end

      def parse_format_spec_string(spec)
        fmt_str, out_str = spec.split(":", 2)
        fmt = parse_symbol(fmt_str, key: :formats)
        out = out_str.nil? || out_str.empty? ? nil : out_str.freeze
        Config::OutputTarget.new(format: fmt, output: out)
      end

      def normalize_path(path)
        PathUtils.normalize(path)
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
    end
  end
end
