# frozen_string_literal: true

require "prism"

module Hurui
  class Schemata
    # Handles runtime installation, uninstallation, eager-loading, and fallback application
    # for compiled Mutant Schemata plans.
    #
    # @api private
    module Installer
      module_function

      def install!(plan, mutations_by_id: nil, logger: nil, root: nil)
        $__hurui_m = 0
        installed_ids = {}
        fallbacks = plan.fallbacks.dup

        begin
          plan.compiled_methods.each do |cm|
            install_compiled_method!(cm, installed_ids, fallbacks, mutations_by_id: mutations_by_id, logger: logger, root: root)
          end
        rescue Exception # rubocop:disable Lint/RescueException
          uninstall!(plan, installed_ids: installed_ids, logger: logger) unless installed_ids.empty?
          raise
        end

        Schemata::Installation.new(installed_ids: installed_ids.freeze, fallbacks: fallbacks.freeze)
      end

      def install_compiled_method!(compiled, installed_ids, fallbacks, mutations_by_id:, logger:, root:)
        target_mod = resolve_or_load_target_module(compiled, root: root, logger: logger)
        unless target_mod
          register_failed_fallbacks!(fallbacks, compiled, mutations_by_id)
          logger&.debug("Schemata skipped #{compiled.subject_name}: could not resolve #{compiled.namespace}")
          return
        end

        eval_def_in_module(
          target_mod, compiled.source, compiled.method_name, compiled.visibility, compiled.singleton,
          compiled.file_path, compiled.start_line,
          lexical_nesting: compiled.lexical_nesting, logger: logger
        )
        compiled.mutation_ids.each { |id| installed_ids[id] = true }
      rescue StandardError, ScriptError => error
        logger&.warn("Schemata install failed for #{compiled.subject_name} (#{error.class}: #{error.message}); using fallback.")
        register_failed_fallbacks!(fallbacks, compiled, mutations_by_id)
      end

      def uninstall!(plan, installed_ids: nil, installation: nil, logger: nil)
        $__hurui_m = 0
        ids = installed_ids || installation&.installed_ids
        plan.compiled_methods.each do |cm|
          next if ids && cm.mutation_ids.none? { |id| ids[id] }

          target_mod = resolve_target_module(cm.namespace, cm.singleton)
          next unless target_mod

          eval_def_in_module(
            target_mod, cm.original_source, cm.method_name, cm.visibility, cm.singleton, cm.file_path, cm.start_line,
            lexical_nesting: cm.lexical_nesting, logger: logger
          )
        rescue StandardError => error
          logger&.debug("Schemata uninstall failed for #{cm.subject_name}: #{error.class}: #{error.message}")
        end
      end

      def apply_fallback(fallback, logger: nil) # rubocop:disable Naming/PredicateMethod
        target_mod = resolve_target_module(fallback.namespace, fallback.singleton)
        return false unless target_mod

        eval_def_in_module(
          target_mod, fallback.mutated_def, fallback.method_name, fallback.visibility, fallback.singleton, fallback.file_path, fallback.start_line,
          lexical_nesting: fallback.lexical_nesting, logger: logger
        )
        true
      end

      def restore_fallback(fallback, logger: nil) # rubocop:disable Naming/PredicateMethod
        target_mod = resolve_target_module(fallback.namespace, fallback.singleton)
        return false unless target_mod

        eval_def_in_module(
          target_mod, fallback.original_def, fallback.method_name, fallback.visibility, fallback.singleton, fallback.file_path, fallback.start_line,
          lexical_nesting: fallback.lexical_nesting, logger: logger
        )
        true
      end

      def resolve_or_load_target_module(compiled_method, root: nil, logger: nil)
        mod = resolve_target_module(compiled_method.namespace, compiled_method.singleton)
        return mod if mod

        full_path = Support::PathUtils.resolve_in_root(compiled_method.file_path, root: root)
        if File.exist?(full_path)
          begin
            require File.expand_path(full_path)
          rescue LoadError, StandardError => error
            logger&.debug("Failed to eager-load #{compiled_method.file_path} for #{compiled_method.namespace}: #{error.class}: #{error.message}")
          end
        end
        resolve_target_module(compiled_method.namespace, compiled_method.singleton)
      end

      def register_failed_fallbacks!(fallbacks, compiled_method, mutations_by_id)
        orig_def = compiled_method.original_source
        retarget_existing_fallbacks!(fallbacks, compiled_method, orig_def)
        return unless mutations_by_id

        compiled_method.mutation_ids.each do |mut_id|
          mut = mutations_by_id[mut_id]
          next unless mut

          rel_off = mut.offset - compiled_method.start_offset
          next if rel_off.negative? || (rel_off + mut.length) > orig_def.bytesize

          mut_def = Source::Splice.apply(orig_def, rel_off, mut.length, mut.replacement)
          next unless Prism.parse_success?(mut_def, encoding: mut_def.encoding)

          fallbacks[mut_id] = DefFallback.new(
            mutation_id: mut_id, namespace: compiled_method.namespace, lexical_nesting: compiled_method.lexical_nesting,
            method_name: compiled_method.method_name, singleton: compiled_method.singleton, visibility: compiled_method.visibility,
            file_path: compiled_method.file_path, start_line: compiled_method.start_line, mutated_def: mut_def, original_def: orig_def
          )
        end
      end

      def retarget_existing_fallbacks!(fallbacks, compiled_method, orig_def)
        fallbacks.each do |mut_id, fb|
          next unless fb.file_path == compiled_method.file_path &&
                      fb.namespace == compiled_method.namespace &&
                      fb.method_name == compiled_method.method_name &&
                      fb.singleton == compiled_method.singleton &&
                      fb.original_def == compiled_method.source

          fallbacks[mut_id] = fb.with(original_def: orig_def)
        end
      end

      def resolve_target_module(namespace, singleton)
        mod = namespace.nil? || namespace.empty? ? Object : Object.const_get(namespace)
        return nil unless mod.is_a?(Module)

        singleton ? mod.singleton_class : mod
      rescue NameError
        nil
      end

      def eval_def_in_module(target_mod, def_source, method_name, visibility, singleton, file_path, start_line, lexical_nesting: [], logger: nil)
        stripped_code = singleton ? def_source.sub(/\A(\s*def\s+)self\./, '\1') : def_source
        def_self = singleton && def_source.match?(/\A\s*def\s+self\./)

        prev_verbose = $VERBOSE
        $VERBOSE = nil
        begin
          Sorbet.redefine_method(target_mod, method_name, visibility, singleton, logger: logger) do
            if lexical_nesting && !lexical_nesting.empty?
              eval_with_lexical_nesting(
                target_mod, lexical_nesting, singleton,
                def_self ? def_source : stripped_code, stripped_code,
                file_path, start_line,
                use_singleton_class: singleton && !def_self
              )
            else
              target_mod.module_eval(stripped_code, file_path, start_line)
            end
          end
        ensure
          $VERBOSE = prev_verbose
        end
      end

      def eval_with_lexical_nesting(target_mod, lexical_nesting, _singleton, code, fallback_code, file_path, start_line, use_singleton_class: false)
        openers = lexical_nesting.each_with_index.map do |(kind, name), idx|
          scoped = idx.zero? && !name.start_with?("::") ? "::#{name}" : name
          "#{kind} #{scoped}"
        end
        openers << "class << self" if use_singleton_class
        closers = Array.new(openers.length, "end").join("; ")
        wrapped = String.new(encoding: code.encoding)
        wrapped << "#{openers.join("; ")}\n"
        wrapped << code
        wrapped << "\n#{closers}"
        eval_line = [start_line - 1, 1].max
        Kernel.eval(wrapped, TOPLEVEL_BINDING, file_path, eval_line) # rubocop:disable Security/Eval
      rescue TypeError, NameError
        target_mod.module_eval(fallback_code, file_path, start_line)
      end
    end
  end
end
