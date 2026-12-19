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

      replacements = {
        "subject" => mutation.subject_name.to_s,
        "location" => mutation.location.to_s,
        "replacement" => mutation.replacement.to_s
      }
      spec.suggestion_hint.gsub(/%<(subject|location|replacement)>s/) { replacements[Regexp.last_match(1)] }
    end
  end
end
