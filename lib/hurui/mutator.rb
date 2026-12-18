# frozen_string_literal: true

require "prism"

module Hurui
  # Single-pass Prism AST mutator supporting `default` (thorough) and `light` profiles,
  # `--skip-sites` noise filtering, `--skip-heredoc-literals`, `--probe-first`,
  # fast `Prism.parse_success?` validation, and zero-full-file-copy deduplication.
  class Mutator
    COMPARISON_SWAPS = {
      :== => ["!="],
      :!= => ["=="],
      :< => ["<=", "=="],
      :<= => ["<", "=="],
      :> => [">=", "=="],
      :>= => [">", "=="],
      :<=> => ["=="]
    }.freeze

    ARITHMETIC_SWAPS = {
      :+ => ["-"],
      :- => ["+"],
      :* => ["/"],
      :/ => ["*"],
      :% => ["/"],
      :** => ["*"]
    }.freeze

    COMPOUND_OP_SWAPS = {
      :+ => "-",
      :- => "+",
      :* => "/",
      :/ => "*"
    }.freeze

    METHOD_NAME_SWAPS = {
      any?: "all?",
      all?: "any?",
      select: "reject",
      reject: "select",
      first: "last",
      last: "first",
      map: "each",
      min: "max",
      max: "min",
      detect: "reject",
      find: "reject",
      present?: "blank?",
      blank?: "present?"
    }.freeze

    CHAIN_REMOVALS = %i[
      compact uniq strip lstrip rstrip downcase upcase reverse sort flatten
      to_i to_f to_s to_a
    ].freeze

    BANG_METHODS = %i[
      sort! uniq! compact! reverse! flatten! strip! downcase! upcase!
      merge! reject! select! map! gsub! sub! chomp! delete_if!
    ].freeze

    LOGGING_METHODS = %i[debug info warn error fatal unknown log].freeze
    DEBUG_OUTPUT_METHODS = %i[puts print p pp warn].freeze
    ERROR_RAISE_METHODS = %i[raise fail].freeze
    REQUIRE_METHODS = %i[require require_relative autoload].freeze

    # Sorbet `T.*` helpers whose runtime type arguments / wrapper calls should not be mutated.
    # For VALUE_FIRST methods (e.g. `T.let(expr, Type)`), only the first argument `expr` is mutated.
    SORBET_VALUE_FIRST_METHODS = %i[let cast assert_type! bind must unsafe].freeze
    SORBET_SKIP_ALL_METHODS = %i[absurd reveal_type].freeze

    # Single-token / atomic literal operators guaranteed syntactically valid
    # when applied to a valid Prism AST node in methods without heredocs,
    # avoiding per-mutation string copies and Prism.parse_success? re-parses
    # during planning. Multi-line / structural operators and heredoc-containing
    # methods always go through Prism.parse_success? validation.
    SAFE_SYNTAX_OPERATORS = {
      boolean_literal: true,
      integer_literal: true,
      float_literal: true,
      string_literal: true,
      symbol_literal: true,
      logical_operator: true,
      comparison_operator: true,
      arithmetic_operator: true,
      range_operator: true,
      method_swap: true,
      bang_method: true,
      safe_navigation: true,
      or_assign_to_assign: true,
      compound_assignment: true,
      control_flow_removal: true
    }.freeze

    OPERATOR_NAMES = %i[
      method_body_raise method_body_nil statement_deletion
      boolean_literal logical_operator boolean_operand_promotion
      ternary_branch conditional_predicate conditional_removal case_when_nil
      integer_literal float_literal string_literal symbol_literal
      range_operator array_literal hash_literal
      return_value_nil return_removal control_flow_removal
      or_assign_to_assign compound_assignment default_arg_nil
      rescue_body_raise ensure_removal negation_removal safe_navigation
      comparison_operator arithmetic_operator binary_operand_promotion
      method_swap bang_method chain_removal call_to_nil
    ].freeze

    def self.operator_names
      OPERATOR_NAMES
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
      @skip_sites = skip_sites.to_h { |site| [site.to_s, true] }
      enabled = Array(enable_operators).map(&:to_sym)
      @enabled_operators = if enabled.empty?
                             nil
                           else
                             set = enabled.to_h { |op| [op, true] }
                             set[:method_body_raise] = true if probe_first
                             set
                           end
      @disabled_operators = (Array(disable_operators) + Array(subject.disabled_operators)).to_h { |op| [op.to_sym, true] }
      @skip_heredoc_literals = skip_heredoc_literals
      @probe_first = probe_first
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
    def skip_site?(name) = @skip_sites.key?(name)
    def skip_heredoc_literals? = @skip_heredoc_literals

    def generate
      def_node = @subject.node
      return [] unless def_node

      emit_probe_mutation(def_node) if @probe_first
      emit_body_level_mutations(def_node)

      visitor = Visitor.new(self)
      def_node.body&.accept(visitor)
      def_node.parameters&.accept(visitor)

      @mutations
    end

    def emit(operator:, offset:, length:, replacement:, whole_body: false)
      op = operator.to_sym
      return if @disabled_operators.key?(op)
      return if @enabled_operators && !@enabled_operators.key?(op)
      return if offset < @def_start || (offset + length) > @subject.end_offset
      return if length == replacement.bytesize && @source.byteslice(offset, length) == replacement

      first_line, last_line = @source_index.line_range(offset, length)
      return unless line_in_scope?(first_line, last_line)

      edit_key = [offset, length, replacement]
      return if @seen_edits.key?(edit_key)

      @seen_edits[edit_key] = true

      if @may_contain_heredoc || !SAFE_SYNTAX_OPERATORS.key?(operator)
        @def_slice ||= @source.byteslice(@def_start, @subject.end_offset - @def_start)
        rel_off = offset - @def_start
        mut_def = +""
        mut_def << @def_slice.byteslice(0, rel_off)
        mut_def << replacement
        mut_def << @def_slice.byteslice(rel_off + length, @def_slice.bytesize - rel_off - length)

        body_hash = mut_def.hash
        return if @seen_bodies[body_hash] == mut_def
        return unless Prism.parse_success?(mut_def)

        @seen_bodies[body_hash] = mut_def
      end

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

    def line_in_scope?(first_line, last_line)
      return true if @line_ranges.nil? || @line_ranges.empty?

      @line_ranges.any? { |range| range.begin <= last_line && first_line <= range.end }
    end

    def emit_probe_mutation(def_node)
      return if @subject.empty_body?

      body = def_node.body
      return unless body

      emit(
        operator: :method_body_raise,
        offset: @subject.body_start_offset,
        length: @subject.body_end_offset - @subject.body_start_offset,
        replacement: "raise(::RuntimeError, 'hurui probe')",
        whole_body: true
      )
    end

    def emit_body_level_mutations(def_node)
      body = def_node.body
      return unless body

      spans = @subject.statement_spans
      if spans.length > 1
        spans.each do |st_start, st_end|
          emit(
            operator: :statement_deletion,
            offset: st_start,
            length: st_end - st_start,
            replacement: ""
          )
        end
      elsif spans.length == 1
        st_start, st_end = spans.first
        unless @source.byteslice(st_start, st_end - st_start).strip == "nil"
          emit(
            operator: :method_body_nil,
            offset: st_start,
            length: st_end - st_start,
            replacement: "nil"
          )
        end
      end
    end

    class Visitor < Prism::Visitor
      def initialize(mutator)
        super()
        @mutator = mutator
      end

      def visit_true_node(node)
        loc = node.location
        @mutator.emit(operator: :boolean_literal, offset: loc.start_offset, length: loc.length, replacement: "false")
      end

      def visit_false_node(node)
        loc = node.location
        @mutator.emit(operator: :boolean_literal, offset: loc.start_offset, length: loc.length, replacement: "true")
      end

      def visit_and_node(node)
        op_loc = node.operator_loc
        repl = op_loc.slice == "&&" ? "||" : "or"
        @mutator.emit(operator: :logical_operator, offset: op_loc.start_offset, length: op_loc.length, replacement: repl)
        if @mutator.thorough?
          loc = node.location
          @mutator.emit(operator: :boolean_operand_promotion, offset: loc.start_offset, length: loc.length,
                        replacement: node.left.location.slice)
          @mutator.emit(operator: :boolean_operand_promotion, offset: loc.start_offset, length: loc.length,
                        replacement: node.right.location.slice)
        end
        super
      end

      def visit_or_node(node)
        op_loc = node.operator_loc
        repl = op_loc.slice == "||" ? "&&" : "and"
        @mutator.emit(operator: :logical_operator, offset: op_loc.start_offset, length: op_loc.length, replacement: repl)
        if @mutator.thorough?
          loc = node.location
          @mutator.emit(operator: :boolean_operand_promotion, offset: loc.start_offset, length: loc.length,
                        replacement: node.left.location.slice)
          @mutator.emit(operator: :boolean_operand_promotion, offset: loc.start_offset, length: loc.length,
                        replacement: node.right.location.slice)
        end
        super
      end

      def visit_if_node(node)
        if node.if_keyword_loc.nil?
          loc = node.location
          if node.statements
            @mutator.emit(operator: :ternary_branch, offset: loc.start_offset, length: loc.length,
                          replacement: node.statements.location.slice)
          end
          if node.subsequent.is_a?(Prism::ElseNode) && node.subsequent.statements
            @mutator.emit(operator: :ternary_branch, offset: loc.start_offset, length: loc.length,
                          replacement: node.subsequent.statements.location.slice)
          end
        else
          emit_predicate_mutations(node.predicate)
          if node.statements && node.subsequent.nil? && node.if_keyword_loc.slice == "if"
            loc = node.location
            @mutator.emit(operator: :conditional_removal, offset: loc.start_offset, length: loc.length,
                          replacement: "nil")
          end
        end
        super
      end

      def visit_unless_node(node)
        emit_predicate_mutations(node.predicate)
        super
      end

      def visit_when_node(node)
        stmts = node.statements
        if stmts && stmts.location.slice.strip != "nil"
          @mutator.emit(operator: :case_when_nil, offset: stmts.location.start_offset,
                        length: stmts.location.length, replacement: "nil")
        end
        super
      end

      def visit_integer_node(node)
        val = node.value
        loc = node.location
        replacements = case val
                       when 0 then ["1"]
                       when 1 then %w[0 2]
                       else ["0", (val + 1).to_s, (val - 1).to_s]
                       end
        replacements.each do |replacement|
          @mutator.emit(operator: :integer_literal, offset: loc.start_offset, length: loc.length, replacement: replacement)
        end
      end

      def visit_float_node(node)
        loc = node.location
        repl = node.value == 0.0 ? "1.0" : "0.0"
        @mutator.emit(operator: :float_literal, offset: loc.start_offset, length: loc.length, replacement: repl)
      end

      def visit_string_node(node)
        opening = node.opening_loc&.slice
        return if opening.nil? || node.unescaped.empty?

        if opening.start_with?("<<")
          return if @mutator.skip_heredoc_literals?

          content_loc = node.content_loc
          @mutator.emit(operator: :string_literal, offset: content_loc.start_offset, length: content_loc.length, replacement: "") if content_loc && !content_loc.slice.empty?
          return
        end

        loc = node.location
        @mutator.emit(operator: :string_literal, offset: loc.start_offset, length: loc.length, replacement: '""')
      end

      def visit_symbol_node(node)
        return unless @mutator.thorough?
        return unless node.opening_loc&.slice&.start_with?(":")

        loc = node.location
        @mutator.emit(operator: :symbol_literal, offset: loc.start_offset, length: loc.length,
                      replacement: ":__hurui_mutated__")
      end

      def visit_range_node(node)
        op_loc = node.operator_loc
        repl = op_loc.slice == ".." ? "..." : ".."
        @mutator.emit(operator: :range_operator, offset: op_loc.start_offset, length: op_loc.length, replacement: repl)
        super
      end

      def visit_array_node(node)
        if node.elements.any? && node.opening_loc
          loc = node.location
          @mutator.emit(operator: :array_literal, offset: loc.start_offset, length: loc.length, replacement: "[]")
        end
        super
      end

      def visit_hash_node(node)
        if node.elements.any? && node.opening_loc
          loc = node.location
          @mutator.emit(operator: :hash_literal, offset: loc.start_offset, length: loc.length, replacement: "{}")
        end
        super
      end

      def visit_return_node(node)
        loc = node.location
        if node.arguments && node.arguments.arguments.length == 1
          arg = node.arguments.arguments.first
          @mutator.emit(operator: :return_value_nil, offset: loc.start_offset, length: loc.length, replacement: "return nil")
          @mutator.emit(operator: :return_removal, offset: loc.start_offset, length: loc.length,
                        replacement: arg.location.slice)
        end
        super
      end

      def visit_next_node(node)
        if node.arguments.nil?
          loc = node.location
          @mutator.emit(operator: :control_flow_removal, offset: loc.start_offset, length: loc.length, replacement: "nil")
        end
        super
      end

      def visit_break_node(node)
        if node.arguments.nil?
          loc = node.location
          @mutator.emit(operator: :control_flow_removal, offset: loc.start_offset, length: loc.length, replacement: "nil")
        end
        super
      end

      def visit_local_variable_or_write_node(node)
        op = node.operator_loc
        @mutator.emit(operator: :or_assign_to_assign, offset: op.start_offset, length: op.length, replacement: "=")
        super
      end

      def visit_instance_variable_or_write_node(node)
        op = node.operator_loc
        @mutator.emit(operator: :or_assign_to_assign, offset: op.start_offset, length: op.length, replacement: "=")
        super
      end

      def visit_local_variable_operator_write_node(node)
        if (swap = COMPOUND_OP_SWAPS[node.binary_operator])
          op = node.binary_operator_loc
          @mutator.emit(operator: :compound_assignment, offset: op.start_offset, length: op.length, replacement: "#{swap}=")
        end
        super
      end

      def visit_instance_variable_operator_write_node(node)
        if (swap = COMPOUND_OP_SWAPS[node.binary_operator])
          op = node.binary_operator_loc
          @mutator.emit(operator: :compound_assignment, offset: op.start_offset, length: op.length, replacement: "#{swap}=")
        end
        super
      end

      def visit_optional_parameter_node(node)
        val = node.value
        unless val.is_a?(Prism::NilNode)
          loc = val.location
          @mutator.emit(operator: :default_arg_nil, offset: loc.start_offset, length: loc.length, replacement: "nil",
                        whole_body: true)
        end
        super
      end

      def visit_optional_keyword_parameter_node(node)
        val = node.value
        unless val.is_a?(Prism::NilNode)
          loc = val.location
          @mutator.emit(operator: :default_arg_nil, offset: loc.start_offset, length: loc.length, replacement: "nil",
                        whole_body: true)
        end
        super
      end

      def visit_rescue_node(node)
        stmts = node.statements
        if stmts
          slice = stmts.location.slice.strip
          unless slice == "raise"
            @mutator.emit(operator: :rescue_body_raise, offset: stmts.location.start_offset,
                          length: stmts.location.length, replacement: "raise", whole_body: true)
          end
        end
        super
      end

      def visit_ensure_node(node)
        stmts = node.statements
        if stmts && stmts.location.slice.strip != "nil"
          @mutator.emit(operator: :ensure_removal, offset: stmts.location.start_offset,
                        length: stmts.location.length, replacement: "nil", whole_body: true)
        end
        super
      end

      def visit_call_node(node)
        return if skip_call_site?(node)

        if sorbet_t_receiver?(node.receiver)
          if SORBET_SKIP_ALL_METHODS.include?(node.name)
            return
          elsif SORBET_VALUE_FIRST_METHODS.include?(node.name)
            first_arg = node.arguments&.arguments&.first
            visit(first_arg) if first_arg
            return
          end
        end

        name = node.name
        msg_loc = node.message_loc

        if name == :! && node.receiver && node.arguments.nil? && msg_loc&.slice == "!"
          loc = node.location
          @mutator.emit(operator: :negation_removal, offset: loc.start_offset, length: loc.length,
                        replacement: node.receiver.location.slice)
        end

        if node.safe_navigation? && node.call_operator_loc
          op_loc = node.call_operator_loc
          @mutator.emit(operator: :safe_navigation, offset: op_loc.start_offset, length: op_loc.length, replacement: ".")
        end

        if msg_loc && node.receiver && node.arguments && node.arguments.arguments.length == 1 && !node.call_operator_loc
          if (swaps = COMPARISON_SWAPS[name])
            swaps.each do |repl|
              @mutator.emit(operator: :comparison_operator, offset: msg_loc.start_offset,
                            length: msg_loc.length, replacement: repl)
            end
          elsif (swaps = ARITHMETIC_SWAPS[name])
            swaps.each do |repl|
              @mutator.emit(operator: :arithmetic_operator, offset: msg_loc.start_offset,
                            length: msg_loc.length, replacement: repl)
            end
            if @mutator.thorough?
              loc = node.location
              @mutator.emit(operator: :binary_operand_promotion, offset: loc.start_offset, length: loc.length,
                            replacement: node.receiver.location.slice)
              @mutator.emit(operator: :binary_operand_promotion, offset: loc.start_offset, length: loc.length,
                            replacement: node.arguments.arguments.first.location.slice)
            end
          end
        end

        if msg_loc && node.receiver && (swap = METHOD_NAME_SWAPS[name])
          @mutator.emit(operator: :method_swap, offset: msg_loc.start_offset, length: msg_loc.length, replacement: swap)
        end

        if msg_loc && node.receiver && BANG_METHODS.include?(name)
          @mutator.emit(operator: :bang_method, offset: msg_loc.start_offset, length: msg_loc.length,
                        replacement: name.to_s.delete_suffix("!"))
        end

        if node.receiver && node.arguments.nil? && node.block.nil? && CHAIN_REMOVALS.include?(name)
          loc = node.location
          @mutator.emit(operator: :chain_removal, offset: loc.start_offset, length: loc.length,
                        replacement: node.receiver.location.slice)
        end

        if @mutator.thorough? && msg_loc && node.receiver && !COMPARISON_SWAPS.key?(name) && !ARITHMETIC_SWAPS.key?(name) && name != :!
          loc = node.location
          @mutator.emit(operator: :call_to_nil, offset: loc.start_offset, length: loc.length, replacement: "nil")
        end

        super
      end

      private

      def emit_predicate_mutations(predicate)
        return if predicate.nil?
        return if predicate.is_a?(Prism::TrueNode) || predicate.is_a?(Prism::FalseNode)

        loc = predicate.location
        @mutator.emit(operator: :conditional_predicate, offset: loc.start_offset, length: loc.length, replacement: "true")
        @mutator.emit(operator: :conditional_predicate, offset: loc.start_offset, length: loc.length, replacement: "false")
      end

      def skip_call_site?(node)
        name = node.name
        return true if @mutator.skip_site?("logging") && LOGGING_METHODS.include?(name) && logger_receiver?(node.receiver)
        return true if @mutator.skip_site?("debug_output") && node.receiver.nil? && DEBUG_OUTPUT_METHODS.include?(name)
        return true if @mutator.skip_site?("error_messages") && node.receiver.nil? && ERROR_RAISE_METHODS.include?(name)
        return true if @mutator.skip_site?("requires") && node.receiver.nil? && REQUIRE_METHODS.include?(name)

        false
      end

      def logger_receiver?(recv)
        return false unless recv

        slice = recv.location.slice
        slice == "logger" || slice.end_with?(".logger") || slice.include?("Logger")
      end

      def sorbet_t_receiver?(recv)
        return false unless recv

        case recv
        when Prism::ConstantReadNode
          recv.name == :T
        when Prism::ConstantPathNode
          recv.parent.nil? && recv.name == :T
        else
          false
        end
      end
    end
  end
end
