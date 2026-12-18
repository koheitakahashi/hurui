# frozen_string_literal: true

module Hurui
  # Generates actionable RSpec test suggestions for surviving or uncovered mutations.
  module Suggestion
    module_function

    def for(mutation)
      hint = operator_hint(mutation)
      <<~SUGGESTION.chomp
        # #{hint}
        it "covers #{mutation.subject_name} (#{mutation.operator} at #{mutation.location})" do
          # Exercise the exact branch/boundary mutated at #{mutation.location}
          # and assert the concrete return value or side effect.
        end
      SUGGESTION
    end

    def operator_hint(mutation)
      case mutation.operator
      when :comparison_operator
        "Add a boundary-value test where the comparison operands are equal (mutated operator to `#{mutation.replacement}`)."
      when :boolean_literal, :logical_operator, :conditional_predicate, :negation_removal
        "Add test cases exercising both truthy and falsy outcomes of this condition."
      when :arithmetic_operator, :compound_assignment
        "Assert the exact numeric result with non-trivial inputs (avoid 0/1 where operators coincide)."
      when :integer_literal, :float_literal, :string_literal, :symbol_literal, :array_literal, :hash_literal
        "Assert the exact literal value used at #{mutation.location} rather than only checking truthiness/type."
      when :return_value_nil, :return_removal, :method_body_nil
        "Assert the concrete return value of #{mutation.subject_name} on this code path."
      when :statement_deletion, :conditional_removal
        "Assert the observable effect or return value produced by this deleted statement."
      when :rescue_body_raise, :ensure_removal
        "Add a test that triggers the rescued exception / ensure cleanup and verifies recovery behavior."
      when :safe_navigation
        "Add a test passing nil as the receiver to verify safe navigation (`&.`) does not raise NoMethodError."
      when :default_arg_nil
        "Add a test calling #{mutation.subject_name} omitting the optional argument and asserting default behavior."
      when :method_swap, :chain_removal, :bang_method
        "Add a test with input data where removing or swapping this collection/string transformation changes the output."
      else
        "Add an assertion covering the behavior mutated by `#{mutation.operator}` at #{mutation.location}."
      end
    end
  end
end
