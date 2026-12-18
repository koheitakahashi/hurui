# frozen_string_literal: true

module Hurui
  module Integration
    # Abstract test-framework integration contract implemented by runners (e.g. {Hurui::RspecRunner}).
    #
    # @api public
    class Base
      def load_specs(_spec_files)
        raise NotImplementedError, "#{self.class}#load_specs must be implemented"
      end

      def run_baseline_isolated(target_files:)
        raise NotImplementedError, "#{self.class}#run_baseline_isolated must be implemented"
      end

      def run_mutation(_mutation, spec_files:, schemata_active: true, probe_on_kill: true)
        raise NotImplementedError, "#{self.class}#run_mutation must be implemented"
      end

      def covered_mutation?(_mutation, **)
        true
      end

      def coverage_available?
        false
      end

      def baseline_duration
        0.0
      end

      def baseline_failures
        []
      end

      def example_durations
        []
      end

      def teardown_context_hooks!
        nil
      end
    end
  end
end
