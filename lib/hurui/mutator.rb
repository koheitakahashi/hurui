# frozen_string_literal: true

require "prism"
require_relative "mutator/context"
require_relative "mutator/operators"
require_relative "mutator/visitor"

module Hurui
  # Single-pass Prism AST mutator supporting `default` (thorough) and `light` profiles,
  # per-operator enable/disable filtering, custom operators, `--skip-sites` noise filtering,
  # `--skip-heredoc-literals`, `--probe-first`, fast `Prism.parse_success?` validation,
  # and zero-full-file-copy deduplication.
  #
  # @api private
  class Mutator
    COMPARISON_SWAPS = Operators::COMPARISON_SWAPS
    ARITHMETIC_SWAPS = Operators::ARITHMETIC_SWAPS
    COMPOUND_OP_SWAPS = Operators::COMPOUND_OP_SWAPS
    METHOD_NAME_SWAPS = Operators::METHOD_NAME_SWAPS
    CHAIN_REMOVALS = Operators::CHAIN_REMOVALS
    BANG_METHODS = Operators::BANG_METHODS
    LOGGING_METHODS = Operators::LOGGING_METHODS
    DEBUG_OUTPUT_METHODS = Operators::DEBUG_OUTPUT_METHODS
    ERROR_RAISE_METHODS = Operators::ERROR_RAISE_METHODS
    REQUIRE_METHODS = Operators::REQUIRE_METHODS
    SORBET_VALUE_FIRST_METHODS = Operators::SORBET_VALUE_FIRST_METHODS
    SORBET_SKIP_ALL_METHODS = Operators::SORBET_SKIP_ALL_METHODS
    SAFE_SYNTAX_OPERATORS = Operators::SAFE_SYNTAX

    def self.operator_names
      Operators.names
    end

    def self.register_operator(name, callable = nil, &)
      Operators.register(name, callable, &)
    end

    def self.unregister_operator(name)
      Operators.unregister(name)
    end

    def self.generate(
      subject,
      source,
      source_index:,
      line_ranges: nil,
      id_counter: nil,
      light: false,
      skip_sites: [],
      skip_heredoc_literals: false,
      probe_first: false,
      enable_operators: [],
      disable_operators: []
    )
      new(
        subject,
        source,
        source_index: source_index,
        line_ranges: line_ranges,
        id_counter: id_counter,
        light: light,
        skip_sites: skip_sites,
        skip_heredoc_literals: skip_heredoc_literals,
        probe_first: probe_first,
        enable_operators: enable_operators,
        disable_operators: disable_operators
      ).generate
    end

    def initialize(
      subject,
      source,
      source_index:,
      line_ranges: nil,
      id_counter: nil,
      light: false,
      skip_sites: [],
      skip_heredoc_literals: false,
      probe_first: false,
      enable_operators: [],
      disable_operators: []
    )
      @subject = subject
      @source = source
      @source_index = source_index
      @line_ranges = line_ranges
      @id_counter = id_counter || [0]
      @light = light
      @skip_sites = skip_sites.to_h { |site| [site.to_sym, true] }
      @skip_heredoc_literals = skip_heredoc_literals
      @probe_first = probe_first
      @enabled_set = build_enabled_set(enable_operators)
      @disabled_set = build_disabled_set(disable_operators, subject.disabled_operators)
      @def_start = subject.start_offset
      @def_slice = nil
      heredoc_pos = source.byteindex("<<", @def_start)
      @may_contain_heredoc = !heredoc_pos.nil? && heredoc_pos < subject.end_offset
      @seen_edits = {}
      @seen_bodies = {}
      @mutations = []
    end

    def light? = @light
    def thorough? = !@light
    def skip_site?(name) = @skip_sites.key?(name.to_sym)
    def skip_heredoc_literals? = @skip_heredoc_literals

    def operator_enabled?(operator)
      op = operator.to_sym
      return false if @disabled_set.key?(op)
      return true if @enabled_set.nil?

      @enabled_set.key?(op)
    end

    def generate
      def_node = @subject.node
      return [] unless def_node

      emit_probe_mutation(def_node) if @probe_first
      emit_body_level_mutations(def_node)

      visitor = Visitor.new(self)
      def_node.body&.accept(visitor)
      def_node.parameters&.accept(visitor)
      run_custom_operators(def_node)

      @mutations
    end

    def emit(operator:, offset:, length:, replacement:, whole_body: false)
      return unless operator_enabled?(operator)
      return if offset < @def_start || (offset + length) > @subject.end_offset
      return if length == replacement.bytesize && @source.byteslice(offset, length) == replacement

      first_line, last_line = @source_index.line_range(offset, length)
      return unless line_in_scope?(first_line, last_line)

      edit_key = [offset, length, replacement]
      return if @seen_edits.key?(edit_key)

      @seen_edits[edit_key] = true
      return unless syntax_and_dedup_valid?(operator, offset, length, replacement)

      @id_counter[0] += 1
      @mutations << Mutation.new(
        id: @id_counter[0],
        file_path: @subject.file_path,
        subject_name: @subject.name,
        operator: operator,
        offset: offset,
        length: length,
        replacement: replacement,
        line: first_line,
        end_line: last_line,
        whole_body: whole_body
      )
    end

    private

    def build_enabled_set(enable_operators)
      list = Array(enable_operators).map(&:to_sym)
      return nil if list.empty?

      set = list.to_h { |op| [op, true] }
      set[:method_body_raise] = true if @probe_first
      set
    end

    def build_disabled_set(disable_operators, subject_disabled)
      list = Array(disable_operators).map(&:to_sym) + Array(subject_disabled).map(&:to_sym)
      if @light
        light_excluded = @enabled_set ? (Operators::LIGHT_EXCLUDED - @enabled_set.keys) : Operators::LIGHT_EXCLUDED
        list.concat(light_excluded)
      end
      list.to_h { |op| [op, true] }
    end

    def syntax_and_dedup_valid?(operator, offset, length, replacement)
      return true if !@may_contain_heredoc && SAFE_SYNTAX_OPERATORS.key?(operator)

      @def_slice ||= @source.byteslice(@def_start, @subject.end_offset - @def_start)
      rel_off = offset - @def_start
      mut_def = +""
      mut_def << @def_slice.byteslice(0, rel_off)
      mut_def << replacement
      mut_def << @def_slice.byteslice(rel_off + length, @def_slice.bytesize - rel_off - length)

      body_hash = mut_def.hash
      return false if @seen_bodies[body_hash] == mut_def
      return false unless Prism.parse_success?(mut_def)

      @seen_bodies[body_hash] = mut_def
      true
    end

    def line_in_scope?(first_line, last_line)
      return true if @line_ranges.nil? || @line_ranges.empty?

      @line_ranges.any? { |range| range.begin <= last_line && first_line <= range.end }
    end

    def emit_probe_mutation(def_node)
      return if @subject.empty_body? || def_node.body.nil?

      emit(
        operator: :method_body_raise,
        offset: @subject.body_start_offset,
        length: @subject.body_end_offset - @subject.body_start_offset,
        replacement: "raise(::RuntimeError, 'hurui probe')",
        whole_body: true
      )
    end

    def emit_body_level_mutations(def_node)
      return unless def_node.body

      spans = @subject.statement_spans
      if spans.length > 1
        spans.each do |st_start, st_end|
          emit(operator: :statement_deletion, offset: st_start, length: st_end - st_start, replacement: "")
        end
      elsif spans.length == 1
        st_start, st_end = spans.first
        return if @source.byteslice(st_start, st_end - st_start).strip == "nil"

        emit(operator: :method_body_nil, offset: st_start, length: st_end - st_start, replacement: "nil")
      end
    end

    def run_custom_operators(def_node)
      Operators.custom_operator_entries.each do |op_name, handler|
        next unless operator_enabled?(op_name)

        context = Context.new(mutator: self, subject: @subject, source: @source, operator: op_name)
        handler.call(def_node, context)
      end
    end
  end
end
