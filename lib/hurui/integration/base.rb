# frozen_string_literal: true

module Hurui
  module Integration
    # Structured outcome returned by {Base#run_mutation}.
    #
    # @api public
    MutationOutcome = Data.define(:status, :killing_test, :examples_run, :duration, :error_message) do
      def initialize(status:, killing_test: nil, examples_run: 0, duration: 0.0, error_message: nil)
        super
      end
    end

    # Abstract test-framework integration contract implemented by runners (e.g. {Hurui::Integration::Rspec}).
    #
    # @api public
    class Base
      def prepare(config:, subject_line_ranges: {}, isolation: nil, logger: nil)
        @config = config
        @subject_line_ranges = subject_line_ranges
        @isolation = isolation
        @logger = logger
        self
      end

      def load_specs(_spec_files)
        raise NotImplementedError, "#{self.class}#load_specs must be implemented"
      end

      def with_suite_hooks
        yield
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

      def cleanup!
        nil
      end
    end
  end
end
