# frozen_string_literal: true

module Hurui
  class Mutator
    # Central catalog of built-in mutation operators, metadata, profile subsets, and custom registry.
    #
    # @api public
    module Operators
      OperatorSpec = Data.define(:name, :description, :light, :safe_syntax, :suggestion_hint)

      CATALOG = [
        OperatorSpec.new(:method_body_raise, "Replace method body with a probe raise (used by --probe-first)", true, false,
                         "Ensure tests invoke this method and assert its observable behavior."),
        OperatorSpec.new(:method_body_nil, "Replace single-statement method body with nil", true, false,
                         "Assert the concrete return value of %<subject>s on this code path."),
        OperatorSpec.new(:statement_deletion, "Delete an individual statement from a multi-statement method body", true, false,
                         "Assert the observable effect or return value produced by this deleted statement."),
        OperatorSpec.new(:boolean_literal, "Flip true <-> false boolean literals", true, true,
                         "Add test cases exercising both truthy and falsy outcomes of this condition."),
        OperatorSpec.new(:logical_operator, "Swap && <-> || and `and` <-> `or`", true, true,
                         "Add test cases exercising both truthy and falsy outcomes of this condition."),
        OperatorSpec.new(:boolean_operand_promotion, "Replace logical expression with left or right operand", false, false,
                         "Add test cases exercising both operands independently in this boolean expression."),
        OperatorSpec.new(:ternary_branch, "Replace ternary expression with true-branch or false-branch", true, false,
                         "Add test cases covering both branches of this ternary expression."),
        OperatorSpec.new(:conditional_predicate, "Force if/unless predicate to true or false", true, false,
                         "Add test cases exercising both truthy and falsy outcomes of this condition."),
        OperatorSpec.new(:conditional_removal, "Replace an if-statement without else with nil", true, false,
                         "Assert the observable effect or return value produced by this deleted statement."),
        OperatorSpec.new(:case_when_nil, "Replace a case `when` branch body with nil", true, false,
                         "Add a test matching this `when` branch and asserting its return value or side effect."),
        OperatorSpec.new(:integer_literal, "Perturb integer literals (0, 1, n+1, n-1)", true, true,
                         "Assert the exact literal value used at %<location>s rather than only checking truthiness/type."),
        OperatorSpec.new(:float_literal, "Perturb float literals (0.0 <-> 1.0)", true, true,
                         "Assert the exact literal value used at %<location>s rather than only checking truthiness/type."),
        OperatorSpec.new(:string_literal, "Replace non-empty string or heredoc contents with empty string", true, true,
                         "Assert the exact literal value used at %<location>s rather than only checking truthiness/type."),
        OperatorSpec.new(:symbol_literal, "Replace symbol literal with :__hurui_mutated__", false, true,
                         "Assert the exact literal value used at %<location>s rather than only checking truthiness/type."),
        OperatorSpec.new(:range_operator, "Swap inclusive (..) <-> exclusive (...) range operators", true, true,
                         "Add a boundary test verifying whether the upper endpoint of this range is included."),
        OperatorSpec.new(:array_literal, "Replace non-empty array literal with [] or drop individual elements", true, false,
                         "Assert the exact literal value used at %<location>s rather than only checking truthiness/type."),
        OperatorSpec.new(:hash_literal, "Replace non-empty hash literal with {} or drop individual entries", true, false,
                         "Assert the exact literal value used at %<location>s rather than only checking truthiness/type."),
        OperatorSpec.new(:regexp_anchor_removal, "Strip start/end anchors (\\A, \\z, \\Z, ^, $) from regular expression literals", true, false,
                         "Add a test with a prefix/suffix mismatch to verify the regular expression anchor at %<location>s."),
        OperatorSpec.new(:return_value_nil, "Replace `return expr` with `return nil`", true, false,
                         "Assert the concrete return value of %<subject>s on this code path."),
        OperatorSpec.new(:return_removal, "Replace `return expr` with bare `expr`", true, false,
                         "Assert the concrete return value of %<subject>s on this code path."),
        OperatorSpec.new(:control_flow_removal, "Replace bare `next` or `break` with nil", true, true,
                         "Add a loop test verifying early `next`/`break` control flow behavior."),
        OperatorSpec.new(:or_assign_to_assign, "Replace `||=` with `=`", true, true,
                         "Add a test where the variable already holds a truthy value before `||=`."),
        OperatorSpec.new(:compound_assignment, "Swap += / -= / *= / /= compound assignments", true, true,
                         "Assert the exact numeric result with non-trivial inputs (avoid 0/1 where operators coincide)."),
        OperatorSpec.new(:default_arg_nil, "Replace optional parameter default value with nil", true, false,
                         "Add a test calling %<subject>s omitting the optional argument and asserting default behavior."),
        OperatorSpec.new(:rescue_body_raise, "Replace rescue body with re-raise", true, false,
                         "Add a test that triggers the rescued exception / ensure cleanup and verifies recovery behavior."),
        OperatorSpec.new(:ensure_removal, "Replace ensure body with nil", true, false,
                         "Add a test that triggers the rescued exception / ensure cleanup and verifies recovery behavior."),
        OperatorSpec.new(:negation_removal, "Remove unary `!` negation", true, false,
                         "Add test cases exercising both truthy and falsy outcomes of this condition."),
        OperatorSpec.new(:safe_navigation, "Replace safe navigation `&.` with `.`", true, true,
                         "Add a test passing nil as the receiver to verify safe navigation (`&.`) does not raise NoMethodError."),
        OperatorSpec.new(:comparison_operator, "Swap boundary/equality comparison operators (==, !=, <, <=, >, >=, <=>)", true, true,
                         "Add a boundary-value test where the comparison operands are equal (mutated operator to `%<replacement>s`)."),
        OperatorSpec.new(:arithmetic_operator, "Swap binary arithmetic operators (+, -, *, /, %, **)", true, true,
                         "Assert the exact numeric result with non-trivial inputs (avoid 0/1 where operators coincide)."),
        OperatorSpec.new(:binary_operand_promotion, "Replace arithmetic expression with left or right operand", false, false,
                         "Assert the exact numeric result with non-trivial inputs where both operands affect the output."),
        OperatorSpec.new(:method_swap, "Swap semantic Enumerable/Rails method pairs (any?/all?, select/reject, first/last, etc.)", true, true,
                         "Add a test with input data where removing or swapping this collection/string transformation changes the output."),
        OperatorSpec.new(:bang_method, "Swap mutating bang methods (sort!, uniq!, etc.) to non-bang equivalents", true, true,
                         "Add a test with input data where removing or swapping this collection/string transformation changes the output."),
        OperatorSpec.new(:chain_removal, "Remove chained transformations (compact, uniq, strip, round, order, where, limit, etc.)", true, false,
                         "Add a test with input data where removing or swapping this collection/string/query transformation changes the output."),
        OperatorSpec.new(:argument_removal, "Remove an individual positional or keyword argument from a method call", false, false,
                         "Add a test verifying that the removed argument at %<location>s changes the method call's behavior."),
        OperatorSpec.new(:call_to_nil, "Replace receiver method call with nil", false, false,
                         "Assert the return value or side effect of this method call.")
      ].freeze

      SPECS_BY_NAME = CATALOG.to_h { |spec| [spec.name, spec] }.freeze
      ALL = CATALOG.map(&:name).freeze
      LIGHT_EXCLUDED = CATALOG.reject(&:light).map(&:name).freeze
      SAFE_SYNTAX = CATALOG.select(&:safe_syntax).to_h { |spec| [spec.name, true] }.freeze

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
        blank?: "present?",
        round: %w[floor ceil],
        floor: "ceil",
        ceil: "floor",
        upcase: "downcase",
        downcase: "upcase"
      }.freeze

      CHAIN_REMOVALS = %i[
        compact uniq strip lstrip rstrip downcase upcase reverse sort flatten round distinct
        to_i to_f to_s to_a
      ].freeze

      QUERY_CHAIN_REMOVALS = %i[
        order reorder where limit offset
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
        def spec_for(name)
          key = name.to_sym
          SPECS_BY_NAME[key] || MUTEX.synchronize { custom_specs[key] }
        end

        def names
          MUTEX.synchronize { (ALL + custom_operators.keys).uniq }
        end

        def light_excluded_names
          MUTEX.synchronize do
            custom_excluded = custom_specs.values.reject(&:light).map(&:name)
            (LIGHT_EXCLUDED + custom_excluded).uniq
          end
        end

        def custom_operator_entries
          MUTEX.synchronize { custom_operators.dup }
        end

        def register(name, callable = nil, description: "", light: true, suggestion_hint: nil, &block)
          op_name = name.to_sym
          handler = callable || block
          raise ConfigurationError, "Custom operator #{op_name} requires a callable or block" unless handler.respond_to?(:call)
          if ALL.include?(op_name)
            raise ConfigurationError,
                  "Cannot override built-in operator '#{op_name}'; register a custom name and disable '#{op_name}' via `disable_operators`"
          end

          hint = suggestion_hint || "Add an assertion covering the behavior mutated by `#{op_name}` at %<location>s."
          spec = OperatorSpec.new(op_name, description.to_s, light ? true : false, false, hint.to_s)
          MUTEX.synchronize do
            custom_operators[op_name] = handler
            custom_specs[op_name] = spec
          end
          op_name
        end

        def unregister(name)
          key = name.to_sym
          MUTEX.synchronize do
            custom_specs.delete(key)
            custom_operators.delete(key)
          end
        end

        def reset!
          MUTEX.synchronize do
            custom_operators.clear
            custom_specs.clear
          end
        end

        private

        def custom_operators
          @custom_operators ||= {}
        end

        def custom_specs
          @custom_specs ||= {}
        end
      end
    end
  end
end
