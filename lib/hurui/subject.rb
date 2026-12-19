# frozen_string_literal: true

module Hurui
  # Immutable, Marshal-friendly public representation of an extracted Ruby method.
  #
  # @api public
  Subject = Data.define(
    :file_path,
    :namespace,
    :method_name,
    :singleton,
    :visibility,
    :start_line,
    :end_line,
    :disabled_operators
  ) do
    def initialize(
      file_path:,
      namespace:,
      method_name:,
      singleton:,
      visibility:,
      start_line:,
      end_line:,
      disabled_operators: []
    )
      super(
        file_path: file_path.to_s.freeze,
        namespace: namespace.to_s.freeze,
        method_name: method_name.to_s.freeze,
        singleton: singleton ? true : false,
        visibility: visibility.to_sym,
        start_line: start_line,
        end_line: end_line,
        disabled_operators: Array(disabled_operators).map(&:to_sym).freeze
      )
    end

    def name
      sep = singleton ? "." : "#"
      namespace.empty? ? "#{sep}#{method_name}" : "#{namespace}#{sep}#{method_name}"
    end

    def singleton? = singleton

    def line_range
      start_line..end_line
    end
  end
end
