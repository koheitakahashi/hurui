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

        plan.compiled_methods.each do |cm|
          target_mod = resolve_or_load_target_module(cm, root: root, logger: logger)
          unless target_mod
            register_failed_fallbacks!(plan, cm, mutations_by_id)
            logger&.debug("Schemata skipped #{cm.subject_name}: could not resolve #{cm.namespace}")
            next
          end

          begin
            eval_def_in_module(
              target_mod, cm.source, cm.method_name, cm.visibility, cm.singleton, cm.file_path, cm.start_line,
              lexical_nesting: cm.lexical_nesting, logger: logger
            )
            cm.mutation_ids.each { |id| installed_ids[id] = true }
          rescue StandardError => error
            logger&.warn("Schemata install failed for #{cm.subject_name} (#{error.class}: #{error.message}); using fallback.")
            register_failed_fallbacks!(plan, cm, mutations_by_id)
          end
        end

        installed_ids
      end

      def uninstall!(plan, installed_ids: nil, logger: nil)
        $__hurui_m = 0
        plan.compiled_methods.each do |cm|
          next if installed_ids && cm.mutation_ids.none? { |id| installed_ids[id] }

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

        full_path = root && !File.absolute_path?(compiled_method.file_path) ? File.join(root, compiled_method.file_path) : compiled_method.file_path
        if File.exist?(full_path)
          begin
            require File.expand_path(full_path)
          rescue LoadError, StandardError => error
            logger&.debug("Failed to eager-load #{compiled_method.file_path} for #{compiled_method.namespace}: #{error.class}: #{error.message}")
          end
        end
        resolve_target_module(compiled_method.namespace, compiled_method.singleton)
      end

      def register_failed_fallbacks!(plan, compiled_method, mutations_by_id)
        return unless mutations_by_id

        orig_def = compiled_method.original_source
        compiled_method.mutation_ids.each do |mut_id|
          plan.schemata_ids.delete(mut_id)
          mut = mutations_by_id[mut_id]
          next unless mut

          rel_off = mut.offset - compiled_method.start_offset
          next if rel_off.negative? || (rel_off + mut.length) > orig_def.bytesize

          mut_def = +""
          mut_def << orig_def.byteslice(0, rel_off)
          mut_def << mut.replacement
          mut_def << orig_def.byteslice(rel_off + mut.length, orig_def.bytesize - rel_off - mut.length)
          next unless Prism.parse_success?(mut_def)

          plan.fallbacks[mut_id] = DefFallback.new(
            mutation_id: mut_id, namespace: compiled_method.namespace, lexical_nesting: compiled_method.lexical_nesting,
            method_name: compiled_method.method_name, singleton: compiled_method.singleton, visibility: compiled_method.visibility,
            file_path: compiled_method.file_path, start_line: compiled_method.start_line, mutated_def: mut_def, original_def: orig_def
          )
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
        code = singleton ? def_source.sub(/\A(\s*def\s+)self\./, '\1') : def_source

        prev_verbose = $VERBOSE
        $VERBOSE = nil
        begin
          Sorbet.redefine_method(target_mod, method_name, visibility, singleton, logger: logger) do
            if lexical_nesting && !lexical_nesting.empty?
              eval_with_lexical_nesting(target_mod, lexical_nesting, singleton, code, file_path, start_line)
            else
              target_mod.module_eval(code, file_path, start_line)
            end
          end
        ensure
          $VERBOSE = prev_verbose
        end
      end

      def eval_with_lexical_nesting(target_mod, lexical_nesting, singleton, code, file_path, start_line)
        openers = lexical_nesting.each_with_index.map do |(kind, name), idx|
          scoped = idx.zero? && !name.start_with?("::") ? "::#{name}" : name
          "#{kind} #{scoped}"
        end
        openers << "class << self" if singleton
        closers = Array.new(openers.length, "end").join("; ")
        wrapped = "#{openers.join("; ")}\n#{code}\n#{closers}"
        eval_line = [start_line - 1, 1].max
        Kernel.eval(wrapped, TOPLEVEL_BINDING, file_path, eval_line) # rubocop:disable Security/Eval
      rescue TypeError, NameError
        target_mod.module_eval(code, file_path, start_line)
      end
    end
  end
end
