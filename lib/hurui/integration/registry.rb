# frozen_string_literal: true

module Hurui
  module Integration
    # Registry of built-in and user-registered test-framework integrations.
    #
    # @api public
    module Registry
      BUILTINS = {
        rspec: :Rspec
      }.freeze

      MUTEX = Mutex.new

      class << self
        def register(name, klass)
          key = coerce_name!(name)
          if BUILTINS.key?(key)
            raise ConfigurationError,
                  "Cannot override built-in integration '#{key}'; register a distinct custom integration name"
          end
          validate_integration_class!(key, klass)

          MUTEX.synchronize { custom[key] = klass }
          key
        end

        def unregister(name)
          MUTEX.synchronize { custom.delete(name.to_sym) }
        end

        def reset!
          MUTEX.synchronize { custom.clear }
        end

        def names
          MUTEX.synchronize { (BUILTINS.keys + custom.keys).uniq }
        end

        def registered?(name)
          key = name.to_sym
          MUTEX.synchronize { custom.key?(key) || BUILTINS.key?(key) }
        end

        def fetch(name, config:, subject_line_ranges: {}, isolation: nil, logger: nil)
          key = name.to_sym
          custom_klass = MUTEX.synchronize { custom[key] }
          klass = custom_klass || (BUILTINS.key?(key) ? Hurui::Integration.const_get(BUILTINS[key]) : nil)
          raise ConfigurationError, "Invalid integration '#{key}'. Expected one of: #{names.join(", ")}" unless klass

          build_instance(klass, config: config, subject_line_ranges: subject_line_ranges, isolation: isolation, logger: logger)
        end

        def prepare_instance(instance, config:, subject_line_ranges: {}, isolation: nil, logger: nil)
          return instance unless instance.respond_to?(:prepare)

          params = instance.method(:prepare).parameters
          accepts_isolation = params.any? do |kind, param_name|
            kind == :keyrest || (param_name == :isolation && %i[key keyreq].include?(kind))
          end

          if accepts_isolation
            instance.prepare(config: config, subject_line_ranges: subject_line_ranges, isolation: isolation, logger: logger)
          else
            instance.prepare(config: config, subject_line_ranges: subject_line_ranges, logger: logger)
          end
          instance
        end

        private

        def custom
          @custom ||= {}
        end

        def coerce_name!(name)
          return name if name.is_a?(Symbol) && !name.empty?
          return name.to_sym if name.is_a?(String) && !name.empty?

          raise ConfigurationError, "Invalid integration name '#{name.inspect}': expected a non-empty String or Symbol"
        end

        def validate_integration_class!(key, klass)
          return if klass.is_a?(Class) && klass < Base

          raise ConfigurationError,
                "Custom integration '#{key}' must be a Class inheriting from Hurui::Integration::Base"
        end

        def build_instance(klass, config:, subject_line_ranges:, isolation:, logger:)
          instance = klass.new
          prepare_instance(
            instance,
            config: config,
            subject_line_ranges: subject_line_ranges,
            isolation: isolation,
            logger: logger
          )
        end
      end
    end
  end
end
