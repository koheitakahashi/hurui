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

      class << self
        def custom
          @custom ||= {}
        end

        def register(name, klass)
          key = name.to_sym
          custom[key] = klass
          key
        end

        def unregister(name)
          custom.delete(name.to_sym)
        end

        def formats
          (BUILTINS.keys + custom.keys).uniq
        end

        def registered?(name)
          key = name.to_sym
          custom.key?(key) || BUILTINS.key?(key)
        end

        def fetch(name, config:)
          key = name.to_sym
          klass = custom[key] || (BUILTINS.key?(key) ? Hurui::Reporter.const_get(BUILTINS[key]) : nil)
          raise ConfigurationError, "Invalid format '#{key}'. Expected one of: #{formats.join(", ")}" unless klass

          klass.new(config: config)
        end
      end
    end
  end
end
