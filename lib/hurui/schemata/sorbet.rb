# frozen_string_literal: true

module Hurui
  class Schemata
    # Transparent Sorbet (`sorbet-runtime`) compatibility layer for Mutant Schemata
    # and fallback method redefinition.
    #
    # @api private
    module Sorbet
      module_function

      def active?
        defined?(::T::Private::Methods) && defined?(::T::Private::DeclState)
      end

      def redefine_method(target_mod, method_name, visibility, singleton, logger: nil, &define_block)
        unless active?
          define_block.call
          apply_visibility(target_mod, method_name, visibility, singleton)
          return
        end

        method_sym = method_name.to_sym
        sig = fetch_signature(target_mod, method_sym, logger: logger)

        T::Private::DeclState.current.without_on_method_added do
          define_block.call
          apply_visibility(target_mod, method_sym, visibility, singleton)
        end

        rewrap_signature(target_mod, method_sym, sig, logger: logger) if sig
      end

      def fetch_signature(target_mod, method_sym, logger: nil)
        return nil unless target_mod.method_defined?(method_sym, false) ||
                          target_mod.private_method_defined?(method_sym, false) ||
                          target_mod.protected_method_defined?(method_sym, false)

        unbound = target_mod.instance_method(method_sym)
        T::Private::Methods.signature_for_method(unbound)
      rescue StandardError => error
        logger&.debug("Sorbet fetch_signature failed for #{target_mod}##{method_sym}: #{error.class}: #{error.message}")
        nil
      end

      def rewrap_signature(target_mod, method_sym, sig, logger: nil)
        return if abstract_signature?(sig)

        new_method = target_mod.instance_method(method_sym)

        if T::Private::Methods.respond_to?(:unwrap_method, true)
          T::Private::Methods.send(:unwrap_method, target_mod, sig, new_method)
        elsif defined?(::T::Private::Methods::CallValidation)
          wrapped = T::Private::Methods::CallValidation.wrap_method_if_needed(target_mod, sig, new_method)
          register_signature(wrapped, sig, logger: logger)
        else
          logger&.warn("Unsupported sorbet-runtime version: could not rewrap signature for #{target_mod}##{method_sym}")
        end
      rescue StandardError => error
        logger&.warn("Sorbet signature rewrap failed for #{target_mod}##{method_sym}: #{error.class}: #{error.message}")
        nil
      end

      def abstract_signature?(sig)
        defined?(::T::Private::Methods::Modes) && sig.mode == T::Private::Methods::Modes.abstract
      rescue StandardError
        false
      end

      def register_signature(method_obj, sig, logger: nil)
        return unless T::Private::Methods.respond_to?(:method_to_key, true)

        key = T::Private::Methods.send(:method_to_key, method_obj)
        table = T::Private::Methods.instance_variable_get(:@signatures_by_method)
        table[key] = sig if table.is_a?(Hash)
      rescue StandardError => error
        logger&.debug("Sorbet register_signature failed: #{error.class}: #{error.message}")
        nil
      end

      def apply_visibility(target_mod, method_sym, visibility, singleton)
        case visibility
        when :private, :protected
          target_mod.send(visibility, method_sym.to_sym)
        when :module_function
          target_mod.send(:module_function, method_sym.to_sym) unless singleton
        end
      end
    end
  end
end
