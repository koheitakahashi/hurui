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

      def normalize_path(path)
        path.delete_prefix("./")
      end
    end
  end
end
