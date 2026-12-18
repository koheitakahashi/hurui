# frozen_string_literal: true

require "prism"

module Hurui
  class Mutator
    # Prism AST visitor emitting built-in mutation operators for a single Subject.
    #
    # @api private
    class Visitor < Prism::Visitor
      def initialize(mutator)
        super()
        @mutator = mutator
      end

      def visit_true_node(node)
        emit_node(:boolean_literal, node, "false")
      end

      def visit_false_node(node)
        emit_node(:boolean_literal, node, "true")
      end

      def visit_and_node(node)
        emit_logical_node(node, node.operator_loc.slice == "&&" ? "||" : "or")
        super
      end

      def visit_or_node(node)
        emit_logical_node(node, node.operator_loc.slice == "||" ? "&&" : "and")
        super
      end

      def visit_if_node(node)
        if node.if_keyword_loc.nil?
          emit_ternary_mutations(node)
        else
          emit_predicate_mutations(node.predicate)
          emit_node(:conditional_removal, node, "nil") if node.statements && node.subsequent.nil? && node.if_keyword_loc.slice == "if"
        end
        super
      end

      def visit_unless_node(node)
        emit_predicate_mutations(node.predicate)
        super
      end

      def visit_when_node(node)
        stmts = node.statements
        emit_loc(:case_when_nil, stmts.location, "nil") if stmts && stmts.location.slice.strip != "nil"
        super
      end

      def visit_integer_node(node)
        val = node.value
        replacements = case val
                       when 0 then ["1"]
                       when 1 then %w[0 2]
                       else ["0", (val + 1).to_s, (val - 1).to_s]
                       end
        replacements.each { |repl| emit_node(:integer_literal, node, repl) }
      end

      def visit_float_node(node)
        emit_node(:float_literal, node, node.value == 0.0 ? "1.0" : "0.0")
      end

      def visit_string_node(node)
        opening = node.opening_loc&.slice
        return if opening.nil? || node.unescaped.empty?

        if opening.start_with?("<<")
          return if @mutator.skip_heredoc_literals?

          content_loc = node.content_loc
          emit_loc(:string_literal, content_loc, "") if content_loc && !content_loc.slice.empty?
          return
        end

        emit_node(:string_literal, node, '""')
      end

      def visit_symbol_node(node)
        return unless node.opening_loc&.slice&.start_with?(":")

        emit_node(:symbol_literal, node, ":__hurui_mutated__")
      end

      def visit_range_node(node)
        op_loc = node.operator_loc
        emit_loc(:range_operator, op_loc, op_loc.slice == ".." ? "..." : "..")
        super
      end

      def visit_array_node(node)
        emit_node(:array_literal, node, "[]") if node.elements.any? && node.opening_loc
        super
      end

      def visit_hash_node(node)
        emit_node(:hash_literal, node, "{}") if node.elements.any? && node.opening_loc
        super
      end

      def visit_return_node(node)
        if node.arguments && node.arguments.arguments.length == 1
          arg = node.arguments.arguments.first
          emit_node(:return_value_nil, node, "return nil")
          emit_node(:return_removal, node, arg.location.slice)
        end
        super
      end

      def visit_next_node(node)
        emit_node(:control_flow_removal, node, "nil") if node.arguments.nil?
        super
      end

      def visit_break_node(node)
        emit_node(:control_flow_removal, node, "nil") if node.arguments.nil?
        super
      end

      def visit_local_variable_or_write_node(node)
        emit_loc(:or_assign_to_assign, node.operator_loc, "=")
        super
      end

      def visit_instance_variable_or_write_node(node)
        emit_loc(:or_assign_to_assign, node.operator_loc, "=")
        super
      end

      def visit_local_variable_operator_write_node(node)
        emit_compound_op(node)
        super
      end

      def visit_instance_variable_operator_write_node(node)
        emit_compound_op(node)
        super
      end

      def visit_optional_parameter_node(node)
        emit_default_arg_nil(node)
        super
      end

      def visit_optional_keyword_parameter_node(node)
        emit_default_arg_nil(node)
        super
      end

      def visit_rescue_node(node)
        stmts = node.statements
        emit_loc(:rescue_body_raise, stmts.location, "raise", whole_body: true) if stmts && stmts.location.slice.strip != "raise"
        super
      end

      def visit_ensure_node(node)
        stmts = node.statements
        emit_loc(:ensure_removal, stmts.location, "nil", whole_body: true) if stmts && stmts.location.slice.strip != "nil"
        super
      end

      def visit_call_node(node)
        return if skip_call_site?(node)
        return if handled_sorbet_t_call?(node)

        emit_call_mutations(node)
        super
      end

      private

      def emit_node(operator, node, replacement, whole_body: false)
        emit_loc(operator, node.location, replacement, whole_body: whole_body)
      end

      def emit_loc(operator, loc, replacement, whole_body: false)
        @mutator.emit(
          operator: operator,
          offset: loc.start_offset,
          length: loc.length,
          replacement: replacement,
          whole_body: whole_body
        )
      end

      def emit_logical_node(node, repl)
        emit_loc(:logical_operator, node.operator_loc, repl)
        emit_node(:boolean_operand_promotion, node, node.left.location.slice)
        emit_node(:boolean_operand_promotion, node, node.right.location.slice)
      end

      def emit_ternary_mutations(node)
        emit_node(:ternary_branch, node, node.statements.location.slice) if node.statements
        return unless node.subsequent.is_a?(Prism::ElseNode) && node.subsequent.statements

        emit_node(:ternary_branch, node, node.subsequent.statements.location.slice)
      end

      def emit_compound_op(node)
        swap = Operators::COMPOUND_OP_SWAPS[node.binary_operator]
        emit_loc(:compound_assignment, node.binary_operator_loc, "#{swap}=") if swap
      end

      def emit_default_arg_nil(node)
        val = node.value
        emit_node(:default_arg_nil, val, "nil", whole_body: true) unless val.is_a?(Prism::NilNode)
      end

      def handled_sorbet_t_call?(node)
        return false unless sorbet_t_receiver?(node.receiver)

        if Operators::SORBET_SKIP_ALL_METHODS.include?(node.name)
          return true
        elsif Operators::SORBET_VALUE_FIRST_METHODS.include?(node.name)
          first_arg = node.arguments&.arguments&.first
          visit(first_arg) if first_arg
          return true
        end

        false
      end

      def emit_call_mutations(node)
        name = node.name
        msg_loc = node.message_loc

        emit_node(:negation_removal, node, node.receiver.location.slice) if name == :! && node.receiver && node.arguments.nil? && msg_loc&.slice == "!"

        emit_loc(:safe_navigation, node.call_operator_loc, ".") if node.safe_navigation? && node.call_operator_loc

        emit_binary_operator_mutations(node, name, msg_loc)
        emit_named_call_mutations(node, name, msg_loc)
      end

      def emit_binary_operator_mutations(node, name, msg_loc)
        return unless msg_loc && node.receiver && node.arguments &&
                      node.arguments.arguments.length == 1 && !node.call_operator_loc

        if (swaps = Operators::COMPARISON_SWAPS[name])
          swaps.each { |repl| emit_loc(:comparison_operator, msg_loc, repl) }
        elsif (swaps = Operators::ARITHMETIC_SWAPS[name])
          swaps.each { |repl| emit_loc(:arithmetic_operator, msg_loc, repl) }
          emit_node(:binary_operand_promotion, node, node.receiver.location.slice)
          emit_node(:binary_operand_promotion, node, node.arguments.arguments.first.location.slice)
        end
      end

      def emit_named_call_mutations(node, name, msg_loc)
        if msg_loc && node.receiver && (swap = Operators::METHOD_NAME_SWAPS[name])
          emit_loc(:method_swap, msg_loc, swap)
        end

        emit_loc(:bang_method, msg_loc, name.to_s.delete_suffix("!")) if msg_loc && node.receiver && Operators::BANG_METHODS.include?(name)

        emit_node(:chain_removal, node, node.receiver.location.slice) if node.receiver && node.arguments.nil? && node.block.nil? && Operators::CHAIN_REMOVALS.include?(name)

        return unless msg_loc && node.receiver &&
                      !Operators::COMPARISON_SWAPS.key?(name) &&
                      !Operators::ARITHMETIC_SWAPS.key?(name) &&
                      name != :!

        emit_node(:call_to_nil, node, "nil")
      end

      def emit_predicate_mutations(predicate)
        return if predicate.nil? || predicate.is_a?(Prism::TrueNode) || predicate.is_a?(Prism::FalseNode)

        emit_node(:conditional_predicate, predicate, "true")
        emit_node(:conditional_predicate, predicate, "false")
      end

      def skip_call_site?(node)
        name = node.name
        return true if @mutator.skip_site?("logging") && Operators::LOGGING_METHODS.include?(name) && logger_receiver?(node.receiver)
        return true if @mutator.skip_site?("debug_output") && node.receiver.nil? && Operators::DEBUG_OUTPUT_METHODS.include?(name)
        return true if @mutator.skip_site?("error_messages") && node.receiver.nil? && Operators::ERROR_RAISE_METHODS.include?(name)
        return true if @mutator.skip_site?("requires") && node.receiver.nil? && Operators::REQUIRE_METHODS.include?(name)

        false
      end

      def logger_receiver?(recv)
        return false unless recv

        slice = recv.location.slice
        slice == "logger" || slice.end_with?(".logger") || slice.include?("Logger")
      end

      def sorbet_t_receiver?(recv)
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
