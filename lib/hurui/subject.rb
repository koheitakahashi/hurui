# frozen_string_literal: true

module Hurui
  # Represents a single Ruby method extracted from a source file via Prism.
  class Subject
    attr_reader :file_path, :namespace, :lexical_nesting, :method_name, :singleton, :visibility,
                :start_offset, :end_offset, :body_start_offset, :body_end_offset,
                :start_line, :end_line, :statement_spans,
                :local_var_writes, :local_var_reads, :endless, :has_rescue
    attr_accessor :node

    def initialize(
      file_path:,
      namespace:,
      method_name:,
      singleton:,
      visibility:,
      start_offset:,
      end_offset:,
      body_start_offset:,
      body_end_offset:,
      start_line:,
      end_line:,
      statement_spans:,
      local_var_writes:,
      local_var_reads:,
      endless:,
      has_rescue:,
      lexical_nesting: [],
      node: nil
    )
      @file_path = file_path
      @namespace = namespace
      @lexical_nesting = lexical_nesting
      @method_name = method_name
      @singleton = singleton
      @visibility = visibility
      @start_offset = start_offset
      @end_offset = end_offset
      @body_start_offset = body_start_offset
      @body_end_offset = body_end_offset
      @start_line = start_line
      @end_line = end_line
      @statement_spans = statement_spans
      @local_var_writes = local_var_writes
      @local_var_reads = local_var_reads
      @endless = endless
      @has_rescue = has_rescue
      @node = node
    end

    def name
      sep = @singleton ? "." : "#"
      @namespace.empty? ? "#{sep}#{@method_name}" : "#{@namespace}#{sep}#{@method_name}"
    end

    def singleton? = @singleton
    def endless? = @endless
    def rescue_clause? = @has_rescue
    def empty_body? = @body_start_offset.nil? || @body_end_offset.nil?

    def line_range
      @start_line..@end_line
    end

    # Drop heavy Prism AST node before shipping across fork/Marshal boundaries.
    def strip_ast!
      @node = nil
      self
    end
  end
end
