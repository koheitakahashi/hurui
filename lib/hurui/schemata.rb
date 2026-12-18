# frozen_string_literal: true

require "prism"

module Hurui
  # Statement-level Mutant Schemata compiler & installer.
  # Compiles eligible mutations of each method into compact `case $__hurui_m` switches
  # so switching between mutations costs a single global integer assignment (~10ns, zero eval).
  #
  # Preserves exact Ruby semantics via:
  #   1. Last-statement deletion promotion (whole-body switch so return value is the prior stmt)
  #   2. Parse-time local-variable resolution non-interference guard
  #   3. Visibility preservation (`public` / `private` / `protected` / singleton methods)
  #   4. Automatic fallback (`DefFallback`) for unsupported constructs (default args, rescue/ensure, etc.)
  class Schemata
    CompiledMethod = Data.define(
      :subject_name, :namespace, :lexical_nesting, :method_name, :singleton,
      :visibility, :file_path, :start_line, :start_offset, :source, :original_source, :mutation_ids
    )
    DefFallback = Data.define(:mutation_id, :namespace, :lexical_nesting, :method_name, :singleton, :visibility, :file_path, :start_line, :mutated_def, :original_def)

    Plan = Data.define(:compiled_methods, :schemata_ids, :fallbacks) do
      def schemata?(mutation_id)
        schemata_ids.key?(mutation_id)
      end

      def fallback_for(mutation_id)
        fallbacks[mutation_id]
      end
    end

    def self.build(source:, subjects:, mutations:)
      new(source: source, subjects: subjects, mutations: mutations).build
    end

    def self.install!(plan, mutations_by_id: nil)
      $__hurui_m = 0
      installed_ids = {}

      plan.compiled_methods.each do |cm|
        target_mod = resolve_or_load_target_module(cm)
        unless target_mod
          register_failed_fallbacks!(plan, cm, mutations_by_id)
          next
        end

        begin
          eval_def_in_module(
            target_mod, cm.source, cm.method_name, cm.visibility, cm.singleton, cm.file_path, cm.start_line,
            lexical_nesting: cm.lexical_nesting
          )
          cm.mutation_ids.each { |id| installed_ids[id] = true }
        rescue StandardError
          register_failed_fallbacks!(plan, cm, mutations_by_id)
        end
      end

      installed_ids
    end

    def self.uninstall!(plan, installed_ids: nil)
      $__hurui_m = 0
      plan.compiled_methods.each do |cm|
        next if installed_ids && cm.mutation_ids.none? { |id| installed_ids[id] }

        target_mod = resolve_target_module(cm.namespace, cm.singleton)
        next unless target_mod

        eval_def_in_module(
          target_mod, cm.original_source, cm.method_name, cm.visibility, cm.singleton, cm.file_path, cm.start_line,
          lexical_nesting: cm.lexical_nesting
        )
      rescue StandardError
        nil
      end
    end

    def self.resolve_or_load_target_module(compiled_method)
      mod = resolve_target_module(compiled_method.namespace, compiled_method.singleton)
      return mod if mod

      if File.exist?(compiled_method.file_path)
        begin
          require File.expand_path(compiled_method.file_path)
        rescue LoadError, StandardError
          nil
        end
      end
      resolve_target_module(compiled_method.namespace, compiled_method.singleton)
    end

    def self.register_failed_fallbacks!(plan, compiled_method, mutations_by_id)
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
          mutation_id: mut_id,
          namespace: compiled_method.namespace,
          lexical_nesting: compiled_method.lexical_nesting,
          method_name: compiled_method.method_name,
          singleton: compiled_method.singleton,
          visibility: compiled_method.visibility,
          file_path: compiled_method.file_path,
          start_line: compiled_method.start_line,
          mutated_def: mut_def,
          original_def: orig_def
        )
      end
    end

    def self.apply_fallback(fallback) # rubocop:disable Naming/PredicateMethod
      target_mod = resolve_target_module(fallback.namespace, fallback.singleton)
      return false unless target_mod

      eval_def_in_module(
        target_mod, fallback.mutated_def, fallback.method_name, fallback.visibility, fallback.singleton, fallback.file_path, fallback.start_line,
        lexical_nesting: fallback.lexical_nesting
      )
      true
    end

    def self.restore_fallback(fallback) # rubocop:disable Naming/PredicateMethod
      target_mod = resolve_target_module(fallback.namespace, fallback.singleton)
      return false unless target_mod

      eval_def_in_module(
        target_mod, fallback.original_def, fallback.method_name, fallback.visibility, fallback.singleton, fallback.file_path, fallback.start_line,
        lexical_nesting: fallback.lexical_nesting
      )
      true
    end

    def self.resolve_target_module(namespace, singleton)
      mod = if namespace.nil? || namespace.empty?
              Object
            else
              Object.const_get(namespace)
            end
      return nil unless mod.is_a?(Module)

      singleton ? mod.singleton_class : mod
    rescue NameError
      nil
    end

    def self.eval_def_in_module(target_mod, def_source, method_name, visibility, singleton, file_path, start_line, lexical_nesting: [])
      code = if singleton
               def_source.sub(/\A(\s*def\s+)self\./, '\1')
             else
               def_source
             end

      prev_verbose = $VERBOSE
      $VERBOSE = nil
      begin
        Sorbet.redefine_method(target_mod, method_name, visibility, singleton) do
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

    # Re-evaluates `code` wrapped in its original lexical `module`/`class` nesting via
    # TOPLEVEL_BINDING so `Module.nesting` and unqualified sibling constant lookups
    # (e.g. `ContentItem` inside `module Spree; module Stock; class Package`) resolve
    # identically to the original source file.
    def self.eval_with_lexical_nesting(target_mod, lexical_nesting, singleton, code, file_path, start_line)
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

    def initialize(source:, subjects:, mutations:)
      @source = source
      @subjects_by_name = subjects.group_by(&:name)
      @mutations_by_subject = mutations.group_by(&:subject_name)
    end

    def build
      compiled_methods = []
      schemata_ids = {}
      fallbacks = {}

      @mutations_by_subject.each do |subject_name, muts|
        matching_subjects = @subjects_by_name[subject_name]
        next unless matching_subjects && !matching_subjects.empty?

        if matching_subjects.length > 1
          muts.each do |mutation|
            owner = matching_subjects.find { |subj| mutation.offset >= subj.start_offset && (mutation.offset + mutation.length) <= subj.end_offset }
            add_fallback(fallbacks, owner, mutation) if owner
          end
          next
        end

        subject = matching_subjects.first

        if schemata_eligible_subject?(subject)
          inline_muts, fb_muts = partition_mutations(subject, muts)
          compiled, rejected_inline = compile_subject_with_fallback(subject, inline_muts) if inline_muts.any?
          fb_muts += rejected_inline if rejected_inline && !rejected_inline.empty?

          if compiled
            compiled_methods << compiled
            compiled.mutation_ids.each { |id| schemata_ids[id] = true }
            fb_muts.each { |mutation| add_fallback(fallbacks, subject, mutation, restore_def: compiled.source) }
          else
            muts.each { |mutation| add_fallback(fallbacks, subject, mutation) }
          end
        else
          muts.each { |mutation| add_fallback(fallbacks, subject, mutation) }
        end
      end

      Plan.new(
        compiled_methods: compiled_methods,
        schemata_ids: schemata_ids,
        fallbacks: fallbacks
      )
    end

    private

    def schemata_eligible_subject?(subject)
      !subject.empty_body? && !subject.endless? && !subject.rescue_clause?
    end

    def partition_mutations(subject, muts)
      inline = []
      fb = []
      b_start = subject.body_start_offset
      b_end = subject.body_end_offset

      muts.each do |mutation|
        m_end = mutation.offset + mutation.length
        if mutation.offset >= b_start && m_end <= b_end && local_var_safe?(subject, mutation)
          inline << mutation
        else
          fb << mutation
        end
      end

      [inline, fb]
    end

    # Ensures that keeping the original statement in an `else` branch will not alter
    # parse-time local-variable resolution when the mutated branch removes a write.
    def local_var_safe?(subject, mutation)
      return true if subject.local_var_writes.empty?

      m_start = mutation.offset
      m_end = m_start + mutation.length

      subject.local_var_writes.each do |var_name, write_spans|
        overlaps_write = write_spans.any? { |ws, we| ws < m_end && m_start < we }
        next unless overlaps_write

        has_other_write = write_spans.any? { |ws, we| we <= m_start || ws >= m_end }
        next if has_other_write

        reads = subject.local_var_reads[var_name]
        next if reads.nil? || reads.empty?

        read_outside = reads.any? { |rs, re| rs < m_start || re > m_end }
        return false if read_outside
      end

      true
    end

    # Compiles `inline_muts` into a single Schemata method. If a rare Ruby syntax edge case
    # prevents the combined switch from parsing, isolates offending mutation(s) safely so
    # valid mutations still run via Schemata while problematic ones fall back cleanly.
    def compile_subject_with_fallback(subject, inline_muts)
      compiled = compile_subject(subject, inline_muts)
      return [compiled, []] if compiled

      valid = []
      rejected = []
      inline_muts.each do |mutation|
        if compile_subject(subject, [mutation])
          valid << mutation
        else
          rejected << mutation
        end
      end

      return [nil, inline_muts] if valid.empty?

      compiled = compile_subject(subject, valid)
      compiled ? [compiled, rejected] : [nil, inline_muts]
    end

    def compile_subject(subject, muts)
      body_start = subject.body_start_offset
      body_end = subject.body_end_offset
      stmts = subject.statement_spans

      by_stmt = Hash.new { |map, key| map[key] = [] }
      whole_body = []

      muts.each do |mutation|
        if mutation.whole_body
          whole_body << mutation
          next
        end

        m_end = mutation.offset + mutation.length
        stmt_idx = stmts.index { |stmt_start, stmt_end| mutation.offset >= stmt_start && m_end <= stmt_end }

        if stmt_idx
          st_s, st_e = stmts[stmt_idx]
          is_last = (stmt_idx + 1 == stmts.length) && stmts.length > 1
          empties = mutation.offset == st_s && m_end == st_e && mutation.replacement.strip.empty?
          if is_last && empties
            whole_body << mutation
          else
            by_stmt[stmt_idx] << mutation
          end
        else
          whole_body << mutation
        end
      end

      mut_ids = muts.map(&:id)
      compiled_body = compile_body_source(body_start, body_end, stmts, by_stmt, whole_body, mut_ids)

      header = @source.byteslice(subject.start_offset, body_start - subject.start_offset)
      footer = @source.byteslice(body_end, subject.end_offset - body_end)
      full_def = "#{header}\n#{compiled_body}\n#{footer}"

      return nil unless Prism.parse_success?(full_def)

      orig_def = @source.byteslice(subject.start_offset, subject.end_offset - subject.start_offset)
      CompiledMethod.new(
        subject_name: subject.name,
        namespace: subject.namespace,
        lexical_nesting: subject.lexical_nesting,
        method_name: subject.method_name,
        singleton: subject.singleton?,
        visibility: subject.visibility,
        file_path: subject.file_path,
        start_line: subject.start_line,
        start_offset: subject.start_offset,
        source: full_def,
        original_source: orig_def,
        mutation_ids: mut_ids
      )
    end

    def compile_body_source(body_start, body_end, stmts, by_stmt, whole_body, mut_ids)
      body = +""
      cursor = body_start

      by_stmt.keys.sort.each do |idx|
        st_s, st_e = stmts[idx]
        body << @source.byteslice(cursor, st_s - cursor)
        body << "case $__hurui_m\n"
        by_stmt[idx].each do |mutation|
          body << "when #{mutation.id} then begin\n"
          body << @source.byteslice(st_s, mutation.offset - st_s)
          body << mutation.replacement
          body << @source.byteslice(mutation.offset + mutation.length, st_e - (mutation.offset + mutation.length))
          body << "\nend\n"
        end
        body << "else begin\n"
        body << @source.byteslice(st_s, st_e - st_s)
        body << "\nend\nend"
        cursor = st_e
      end
      body << @source.byteslice(cursor, body_end - cursor)

      compiled = if whole_body.empty?
                   body
                 else
                   wrapped = +"case $__hurui_m\n"
                   whole_body.each do |mutation|
                     wrapped << "when #{mutation.id} then begin\n"
                     wrapped << @source.byteslice(body_start, mutation.offset - body_start)
                     wrapped << mutation.replacement
                     wrapped << @source.byteslice(mutation.offset + mutation.length, body_end - (mutation.offset + mutation.length))
                     wrapped << "\nend\n"
                   end
                   wrapped << "else begin\n"
                   wrapped << body
                   wrapped << "\nend\nend"
                   wrapped
                 end

      if by_stmt.size >= 2 || (!whole_body.empty? && !by_stmt.empty?)
        min_id, max_id = mut_ids.minmax
        cond = min_id == max_id ? "$__hurui_m == #{min_id}" : "$__hurui_m && $__hurui_m >= #{min_id} && $__hurui_m <= #{max_id}"
        orig_body = @source.byteslice(body_start, body_end - body_start)
        return "unless #{cond}\n#{orig_body}\nelse\n#{compiled}\nend"
      end

      compiled
    end

    def add_fallback(fallbacks, subject, mutation, restore_def: nil)
      def_start = subject.start_offset
      orig_def = @source.byteslice(def_start, subject.end_offset - def_start)
      rel_off = mutation.offset - def_start
      return if rel_off.negative? || (rel_off + mutation.length) > orig_def.bytesize

      mut_def = +""
      mut_def << orig_def.byteslice(0, rel_off)
      mut_def << mutation.replacement
      mut_def << orig_def.byteslice(rel_off + mutation.length, orig_def.bytesize - rel_off - mutation.length)
      return unless Prism.parse_success?(mut_def)

      fallbacks[mutation.id] = DefFallback.new(
        mutation_id: mutation.id,
        namespace: subject.namespace,
        lexical_nesting: subject.lexical_nesting,
        method_name: subject.method_name,
        singleton: subject.singleton?,
        visibility: subject.visibility,
        file_path: subject.file_path,
        start_line: subject.start_line,
        mutated_def: mut_def,
        original_def: restore_def || orig_def
      )
    end
  end
end
