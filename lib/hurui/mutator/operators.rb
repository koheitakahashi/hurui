# frozen_string_literal: true

module Hurui
  class Mutator
    # Central catalog of built-in mutation operators and profile subsets.
    #
    # @api public
    module Operators
      ALL = %i[
        method_body_raise
        method_body_nil
        statement_deletion
        boolean_literal
        logical_operator
        boolean_operand_promotion
        ternary_branch
        conditional_predicate
        conditional_removal
        case_when_nil
        integer_literal
        float_literal
        string_literal
        symbol_literal
        range_operator
        array_literal
        hash_literal
        return_value_nil
        return_removal
        control_flow_removal
        or_assign_to_assign
        compound_assignment
        default_arg_nil
        rescue_body_raise
        ensure_removal
        negation_removal
        safe_navigation
        comparison_operator
        arithmetic_operator
        binary_operand_promotion
        method_swap
        bang_method
        chain_removal
        call_to_nil
      ].freeze

      LIGHT_EXCLUDED = %i[
        boolean_operand_promotion
        binary_operand_promotion
        symbol_literal
        call_to_nil
      ].freeze

      SAFE_SYNTAX = %i[
        boolean_literal
        integer_literal
        float_literal
        string_literal
        symbol_literal
        logical_operator
        comparison_operator
        arithmetic_operator
        range_operator
        method_swap
        bang_method
        safe_navigation
        or_assign_to_assign
        compound_assignment
        control_flow_removal
      ].to_h { |op| [op, true] }.freeze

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

      SORBET_VALUE_FIRST_METHODS = %i[let cast assert_type! bind must unsafe].freeze
      SORBET_SKIP_ALL_METHODS = %i[absurd reveal_type].freeze

      MUTEX = Mutex.new

      class << self
        def names
          MUTEX.synchronize { (ALL + custom_operators.keys).uniq }
        end

        def custom_operators
          @custom_operators ||= {}
        end

        def custom_operator_entries
          MUTEX.synchronize { custom_operators.dup }
        end

        def register(name, callable = nil, &block)
          op_name = name.to_sym
          handler = callable || block
          raise ConfigurationError, "Custom operator #{op_name} requires a callable or block" unless handler.respond_to?(:call)
          if ALL.include?(op_name)
            raise ConfigurationError,
                  "Cannot override built-in operator '#{op_name}'; register a custom name and disable '#{op_name}' via `disable_operators`"
          end

          MUTEX.synchronize { custom_operators[op_name] = handler }
          op_name
        end

        def unregister(name)
          MUTEX.synchronize { custom_operators.delete(name.to_sym) }
        end
      end
    end
  end
end
