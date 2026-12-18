# frozen_string_literal: true

module Hurui
  # Generates actionable RSpec test suggestions for surviving or uncovered mutations,
  # sourcing operator-specific hints from {Hurui::Mutator::Operators::CATALOG}.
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
      spec = Mutator::Operators.spec_for(mutation.operator)
      return "Add an assertion covering the behavior mutated by `#{mutation.operator}` at #{mutation.location}." unless spec

      format(
        spec.suggestion_hint,
        subject: mutation.subject_name,
        location: mutation.location,
        replacement: mutation.replacement
      )
    end
  end
end
