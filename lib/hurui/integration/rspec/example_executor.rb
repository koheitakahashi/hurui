# frozen_string_literal: true

module Hurui
  module Integration
    class Rspec < Base
      # Isolates all interactions with RSpec's `Example#run` and internal hook/reset APIs
      # into a single adapter class for easier long-term maintenance across rspec-core releases.
      #
      # @api private
      class ExampleExecutor
        class NullReporter
          def example_started(_example) = nil
          def example_passed(_example) = nil
          def example_failed(_example) = nil
          def example_pending(_example) = nil
          def example_finished(_example) = nil
          def example_group_started(_group) = nil
          def example_group_finished(_group) = nil
          def message(_msg) = nil
          def deprecation(*_args, **_kwargs) = nil
          def publish(_event, **_args) = nil

          def method_missing(_name, *_args, **_kwargs, &)
            nil
          end

          def respond_to_missing?(_name, _include_private = false)
            true
          end
        end

        attr_reader :null_reporter

        def initialize(logger: nil)
          @null_reporter = NullReporter.new
          @active_context_stack = []
          @initialized_ancestors = {}.compare_by_identity
          @logger = logger
        end

        def run_before_suite_hooks!
          cfg = RSpec.configuration
          unless cfg.respond_to?(:run_suite_hooks, true)
            @logger&.warn("RSpec.configuration#run_suite_hooks not found; before(:suite) hooks may be skipped on this rspec-core version.")
            return
          end

          before_hooks = cfg.instance_variable_get(:@before_suite_hooks)
          return if before_hooks.nil? || before_hooks.empty?

          prev_scope = RSpec.current_scope
          RSpec.current_scope = :before_suite_hook
          cfg.send(:run_suite_hooks, "a `before(:suite)` hook", before_hooks)
        ensure
          RSpec.current_scope = prev_scope || :suite
        end

        def group_has_context_hooks?(group)
          return false unless group.hooks

          group.parent_groups.any? do |ancestor|
            hooks = ancestor.hooks
            next false unless hooks

            before_hooks = begin
              hooks.send(:hooks_for, :before, :context)
            rescue StandardError
              []
            end
            after_hooks = begin
              hooks.send(:hooks_for, :after, :context)
            rescue StandardError
              []
            end
            !before_hooks.empty? || !after_hooks.empty?
          end
        rescue StandardError
          true
        end

        def run_example(entry)
          transition_context_stack!(entry) if entry.has_context_hooks || !@active_context_stack.empty?
          run_example_raw(entry)
        rescue SignalException, NoMemoryError
          raise
        rescue Exception => error # rubocop:disable Lint/RescueException
          [false, error]
        end

        def teardown_context_hooks!
          while (grp = @active_context_stack.pop)
            begin
              grp.run_after_context_hooks(grp.new)
            rescue StandardError
              nil
            end
          end
        end

        private

        def transition_context_stack!(entry)
          target = entry.has_context_hooks ? entry.group.parent_groups.reverse : []
          common = 0
          common += 1 while common < @active_context_stack.length && common < target.length && @active_context_stack[common] == target[common]

          while @active_context_stack.length > common
            grp = @active_context_stack.pop
            grp.run_after_context_hooks(grp.new)
          end

          while @active_context_stack.length < target.length
            grp = target[@active_context_stack.length]
            grp.run_before_context_hooks(grp.new)
            @active_context_stack << grp
          end
        end

        def run_example_raw(entry)
          ex = entry.example
          reset_example!(ex)
          ensure_ancestors_initialized!(entry.group)
          instance = entry.group.new
          if entry.has_context_hooks && entry.group.respond_to?(:set_ivars) && entry.group.respond_to?(:before_context_ivars)
            entry.group.set_ivars(instance, entry.group.before_context_ivars)
          end
          passed = ex.run(instance, @null_reporter)
          exc = ex.exception
          [passed && exc.nil?, exc]
        rescue SignalException, NoMemoryError
          raise
        rescue Exception => error # rubocop:disable Lint/RescueException
          [false, error]
        end

        def ensure_ancestors_initialized!(group)
          return unless group.respond_to?(:parent_groups)

          ancestors = group.parent_groups
          return if ancestors.length <= 1

          ancestors[1..].reverse_each do |ancestor|
            next if @initialized_ancestors[ancestor]

            @initialized_ancestors[ancestor] = true
            ancestor.new if ancestor.is_a?(Class) && ancestor.method(:new).owner != Class
          end
        rescue StandardError
          nil
        end

        def reset_example!(example)
          example.instance_variable_set(:@exception, nil)
          example.instance_variable_set(:@execution_result, RSpec::Core::Example::ExecutionResult.new)
          example.metadata[:execution_result] = example.execution_result
          example.instance_variable_set(:@example_group_instance, nil)
          example.attempts = 0 if example.respond_to?(:attempts=)
          example.instance_variable_set(:@attempts, 0) if example.instance_variable_defined?(:@attempts)
          example.metadata.delete(:retry_attempts)
          example.metadata.delete(:retry_exceptions)
        end
      end
    end
  end
end
