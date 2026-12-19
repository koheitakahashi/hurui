# frozen_string_literal: true

require "prism"
require_relative "schemata/installer"
require_relative "schemata/sorbet"

module Hurui
  # Statement-level Mutant Schemata compiler & installer.
  # Compiles eligible mutations of each method into compact `case $__hurui_m` switches
  # so switching between mutations costs a single global integer assignment (~10ns, zero eval).
  #
  # @api private
  class Schemata
    CompiledMethod = Data.define(
      :subject_name, :namespace, :lexical_nesting, :method_name, :singleton,
      :visibility, :file_path, :start_line, :start_offset, :source, :original_source, :mutation_ids
    )
    DefFallback = Data.define(
      :mutation_id, :namespace, :lexical_nesting, :method_name, :singleton,
      :visibility, :file_path, :start_line, :mutated_def, :original_def
    )

    Plan = Data.define(:compiled_methods, :schemata_ids, :fallbacks) do
      def schemata?(mutation_id) = schemata_ids.key?(mutation_id)
      def fallback_for(mutation_id) = fallbacks[mutation_id]
    end

    Installation = Data.define(:installed_ids, :fallbacks) do
      def schemata?(mutation_id) = installed_ids.key?(mutation_id)
      def fallback_for(mutation_id) = fallbacks[mutation_id]
    end

    def self.build(source:, subjects:, mutations:)
      new(source: source, subjects: subjects, mutations: mutations).build
    end

    def self.install!(plan, **) = Installer.install!(plan, **)
    def self.uninstall!(plan, **) = Installer.uninstall!(plan, **)
    def self.apply_fallback(fallback, **) = Installer.apply_fallback(fallback, **)
    def self.restore_fallback(fallback, **) = Installer.restore_fallback(fallback, **)
    def self.resolve_target_module(namespace, singleton) = Installer.resolve_target_module(namespace, singleton)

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
          add_duplicate_subject_fallbacks(fallbacks, matching_subjects, muts)
          next
        end

        build_for_subject(matching_subjects.first, muts, compiled_methods, schemata_ids, fallbacks)
      end

      Plan.new(compiled_methods: compiled_methods, schemata_ids: schemata_ids, fallbacks: fallbacks)
    end

    private

    def add_duplicate_subject_fallbacks(fallbacks, matching_subjects, muts)
      muts.each do |mutation|
        owner = matching_subjects.find { |subj| mutation.offset >= subj.start_offset && (mutation.offset + mutation.length) <= subj.end_offset }
        add_fallback(fallbacks, owner, mutation) if owner
      end
    end

    def build_for_subject(subject, muts, compiled_methods, schemata_ids, fallbacks)
      unless schemata_eligible_subject?(subject)
        muts.each { |mutation| add_fallback(fallbacks, subject, mutation) }
        return
      end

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
    end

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

    def local_var_safe?(subject, mutation)
      return true if subject.local_var_writes.empty?

      m_start = mutation.offset
      m_end = m_start + mutation.length

      subject.local_var_writes.each do |var_name, write_spans|
        next unless write_spans.any? { |ws, we| ws < m_end && m_start < we }
        next if write_spans.any? { |ws, we| we <= m_start || ws >= m_end }

        reads = subject.local_var_reads[var_name]
        next if reads.nil? || reads.empty?

        return false if reads.any? { |rs, re| rs < m_start || re > m_end }
      end

      true
    end

    def compile_subject_with_fallback(subject, inline_muts)
      compiled = compile_subject(subject, inline_muts)
      return [compiled, []] if compiled

      valid = []
      rejected = []
      inline_muts.each { |mutation| compile_subject(subject, [mutation]) ? valid << mutation : rejected << mutation }
      return [nil, inline_muts] if valid.empty?

      compiled = compile_subject(subject, valid)
      compiled ? [compiled, rejected] : [nil, inline_muts]
    end

    def compile_subject(subject, muts)
      body_start = subject.body_start_offset
      body_end = subject.body_end_offset
      stmts = subject.statement_spans

      by_stmt, whole_body = group_mutations_by_statement(muts, stmts)
      mut_ids = muts.map(&:id)
      compiled_body = compile_body_source(body_start, body_end, stmts, by_stmt, whole_body, mut_ids)

      header = @source.byteslice(subject.start_offset, body_start - subject.start_offset)
      footer = @source.byteslice(body_end, subject.end_offset - body_end)
      full_def = join_encoded(header, "\n", compiled_body, "\n", footer)
      return nil unless Prism.parse_success?(full_def, encoding: full_def.encoding)

      orig_def = @source.byteslice(subject.start_offset, subject.end_offset - subject.start_offset)
      CompiledMethod.new(
        subject_name: subject.name, namespace: subject.namespace, lexical_nesting: subject.lexical_nesting,
        method_name: subject.method_name, singleton: subject.singleton?, visibility: subject.visibility,
        file_path: subject.file_path, start_line: subject.start_line, start_offset: subject.start_offset,
        source: full_def, original_source: orig_def, mutation_ids: mut_ids
      )
    end

    def group_mutations_by_statement(muts, stmts)
      by_stmt = Hash.new { |hash, key| hash[key] = [] }
      whole_body = []

      muts.each do |mutation|
        if mutation.whole_body
          whole_body << mutation
          next
        end

        m_end = mutation.offset + mutation.length
        stmt_idx = stmts.index { |st_start, st_end| mutation.offset >= st_start && m_end <= st_end }

        if stmt_idx
          st_s, st_e = stmts[stmt_idx]
          is_last = (stmt_idx + 1 == stmts.length) && stmts.length > 1
          empties = mutation.offset == st_s && m_end == st_e && mutation.replacement.strip.empty?
          is_last && empties ? whole_body << mutation : by_stmt[stmt_idx] << mutation
        else
          whole_body << mutation
        end
      end

      [by_stmt, whole_body]
    end

    def compile_body_source(body_start, body_end, stmts, by_stmt, whole_body, mut_ids)
      body = build_statement_switches(body_start, body_end, stmts, by_stmt)
      compiled = whole_body.empty? ? body : wrap_whole_body_switch(body_start, body_end, whole_body, body)

      if by_stmt.size >= 2 || (!whole_body.empty? && !by_stmt.empty?)
        min_id, max_id = mut_ids.minmax
        cond = min_id == max_id ? "$__hurui_m == #{min_id}" : "$__hurui_m && $__hurui_m >= #{min_id} && $__hurui_m <= #{max_id}"
        orig_body = @source.byteslice(body_start, body_end - body_start)
        return join_encoded("unless #{cond}\n", orig_body, "\nelse\n", compiled, "\nend")
      end

      compiled
    end

    def build_statement_switches(body_start, body_end, stmts, by_stmt)
      body = String.new(encoding: @source.encoding)
      cursor = body_start

      by_stmt.keys.sort.each do |idx|
        st_s, st_e = stmts[idx]
        body << @source.byteslice(cursor, st_s - cursor)
        body << "case $__hurui_m\n"
        by_stmt[idx].each do |mutation|
          body << "when #{mutation.id} then begin\n"
          body << @source.byteslice(st_s, mutation.offset - st_s)
          body << encode_fragment(mutation.replacement)
          body << @source.byteslice(mutation.offset + mutation.length, st_e - (mutation.offset + mutation.length))
          body << "\nend\n"
        end
        body << "else begin\n"
        body << @source.byteslice(st_s, st_e - st_s)
        body << "\nend\nend"
        cursor = st_e
      end
      body << @source.byteslice(cursor, body_end - cursor)
      body
    end

    def wrap_whole_body_switch(body_start, body_end, whole_body, inner_body)
      wrapped = String.new("case $__hurui_m\n", encoding: @source.encoding)
      whole_body.each do |mutation|
        wrapped << "when #{mutation.id} then begin\n"
        wrapped << @source.byteslice(body_start, mutation.offset - body_start)
        wrapped << encode_fragment(mutation.replacement)
        wrapped << @source.byteslice(mutation.offset + mutation.length, body_end - (mutation.offset + mutation.length))
        wrapped << "\nend\n"
      end
      wrapped << "else begin\n"
      wrapped << inner_body
      wrapped << "\nend\nend"
      wrapped
    end

    def join_encoded(*parts)
      out = String.new(encoding: @source.encoding)
      parts.each { |part| out << encode_fragment(part) }
      out
    end

    def encode_fragment(str)
      str.encoding == @source.encoding ? str : str.encode(@source.encoding)
    end

    def add_fallback(fallbacks, subject, mutation, restore_def: nil)
      def_start = subject.start_offset
      orig_def = @source.byteslice(def_start, subject.end_offset - def_start)
      rel_off = mutation.offset - def_start
      return if rel_off.negative? || (rel_off + mutation.length) > orig_def.bytesize

      mut_def = Source::Splice.apply(orig_def, rel_off, mutation.length, mutation.replacement)
      return unless Prism.parse_success?(mut_def, encoding: mut_def.encoding)

      fallbacks[mutation.id] = DefFallback.new(
        mutation_id: mutation.id, namespace: subject.namespace, lexical_nesting: subject.lexical_nesting,
        method_name: subject.method_name, singleton: subject.singleton?, visibility: subject.visibility,
        file_path: subject.file_path, start_line: subject.start_line,
        mutated_def: mut_def, original_def: restore_def || orig_def
      )
    end
  end
end
