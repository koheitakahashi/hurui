# frozen_string_literal: true

module Hurui
  module Reporter
    # Registry of built-in and user-registered reporters.
    #
    # @api public
    module Registry
      BUILTINS = {
        text: :Text,
        json: :Json,
        html: :Html,
        github: :Github
      }.freeze

      MUTEX = Mutex.new

      class << self
        def custom
          @custom ||= {}
        end

        def register(name, klass)
          key = coerce_name!(name)
          if BUILTINS.key?(key)
            raise ConfigurationError,
                  "Cannot override built-in reporter '#{key}'; register a distinct custom format name"
          end
          validate_reporter_class!(key, klass)

          MUTEX.synchronize { custom[key] = klass }
          key
        end

        def unregister(name)
          MUTEX.synchronize { custom.delete(name.to_sym) }
        end

        def reset!
          MUTEX.synchronize { custom.clear }
        end

        def formats
          MUTEX.synchronize { (BUILTINS.keys + custom.keys).uniq }
        end

        def registered?(name)
          key = name.to_sym
          MUTEX.synchronize { custom.key?(key) || BUILTINS.key?(key) }
        end

        def fetch(name, config:)
          key = name.to_sym
          klass = MUTEX.synchronize do
            custom[key] || (BUILTINS.key?(key) ? Hurui::Reporter.const_get(BUILTINS[key]) : nil)
          end
          raise ConfigurationError, "Invalid format '#{key}'. Expected one of: #{formats.join(", ")}" unless klass

          klass.new(config: config)
        end

        private

        def coerce_name!(name)
          return name if name.is_a?(Symbol) && !name.empty?
          return name.to_sym if name.is_a?(String) && !name.empty?

          raise ConfigurationError, "Invalid reporter name '#{name.inspect}': expected a non-empty String or Symbol"
        end

        def validate_reporter_class!(key, klass)
          valid_class = klass.is_a?(Class) && klass != Reporter::Base && klass.method_defined?(:render)
          if valid_class
            params = klass.instance_method(:render).parameters
            accepts_color = params.any? { |kind, param_name| kind == :keyrest || (param_name == :color && %i[key keyreq].include?(kind)) }
            return if accepts_color
          end

          raise ConfigurationError,
                "Custom reporter '#{key}' must be a Class implementing #render(report, color: false)"
        end
      end
    end
  end
end
