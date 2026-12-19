# frozen_string_literal: true

module Hurui
  class Runner
    # Plans mutation testing targets: resolves files, extracts subjects, resolves specs,
    # generates mutations, and checks the incremental verdict cache.
    #
    # @api private
    class Planner
      Plan = Struct.new(
        :cache, :source_indices, :sources_by_file, :subjects_by_file,
        :spec_files_by_source, :all_mutations, :unresolved_results,
        :cached_results, :cached_count, :disabled_count,
        :cache_keys_by_subject, :uncached_mutations_by_subject, :subject_start_offsets,
        :subject_id_by_mutation,
        keyword_init: true
      )

      def initialize(config:, logger:)
        @config = config
        @logger = logger
      end

      def extract_subjects
        resolved = @config.resolve_targets
        subjects = []
        resolved.target_files.each do |file|
          full = @config.resolve_in_root(file)
          raise Hurui::TargetNotFoundError, "Target file not found: #{file}" unless File.exist?(full)

          source = Source::Splice.read_ruby_file(full)
          index = Source::Index.new(source)
          file_ranges = resolved.line_ranges[file]
          Source::SubjectExtractor.extract(file, source, source_index: index, logger: @logger).each do |subj|
            next unless @config.subject_matches_target?(subj)
            next unless subject_in_line_ranges?(subj, file_ranges)

            subjects << subj.to_public_subject
          end
        end
        subjects
      end

      def build
        resolved = @config.resolve_targets
        spec_resolver = Source::SpecResolver.new(@config)
        cache = @config.cache.enabled? ? Cache.new(dir: @config.cache.dir, config: @config, logger: @logger) : nil
        plan = new_plan(cache)
        id_counter = [0]

        resolved.target_files.each do |file|
          plan_file(file, resolved.line_ranges[file], spec_resolver, plan, id_counter)
        end

        plan.subjects_by_file.each_value { |list| list.each(&:strip_ast!) }
        plan
      end

      private

      def new_plan(cache)
        Plan.new(
          cache: cache,
          source_indices: {},
          sources_by_file: {},
          subjects_by_file: {},
          spec_files_by_source: {},
          all_mutations: [],
          unresolved_results: [],
          cached_results: [],
          cached_count: 0,
          disabled_count: 0,
          cache_keys_by_subject: {},
          uncached_mutations_by_subject: Hash.new { |hash, key| hash[key] = [] },
          subject_start_offsets: {},
          subject_id_by_mutation: {}
        )
      end

      def plan_file(file, file_line_ranges, spec_resolver, plan, id_counter)
        full = @config.resolve_in_root(file)
        raise Hurui::TargetNotFoundError, "Target file not found: #{file}" unless File.exist?(full)

        source = Source::Splice.read_ruby_file(full)
        index = Source::Index.new(source)
        plan.sources_by_file[file] = source
        plan.source_indices[file] = index

        extraction = Source::SubjectExtractor.extract_with_stats(file, source, source_index: index, logger: @logger)
        plan.disabled_count += extraction.disabled_count
        subjects = extraction.subjects.select { |subj| @config.subject_matches_target?(subj) }
        plan.subjects_by_file[file] = subjects

        resolved_specs = spec_resolver.resolve(file)
        plan.spec_files_by_source[file] = resolved_specs

        subjects.each do |subject|
          plan_subject(subject, file, source, index, file_line_ranges, resolved_specs, plan, id_counter)
        end
      end

      def plan_subject(subject, file, source, index, file_line_ranges, resolved_specs, plan, id_counter)
        muts = Mutator.generate(
          subject, source,
          source_index: index,
          policy: @config.mutation,
          line_ranges: file_line_ranges,
          id_counter: id_counter
        )
        return if muts.empty?

        if resolved_specs.empty?
          muts.each do |mutation|
            plan.unresolved_results << MutationResult.new(
              mutation: mutation, status: :unresolved, error_message: "No matching spec file resolved for #{file}"
            )
          end
          return
        end

        subject_id = [file, subject.name, subject.start_offset]
        plan.subject_start_offsets[subject_id] = subject.start_offset

        if plan.cache
          key = plan.cache.subject_key(subject, source, resolved_specs)
          if (hit = plan.cache.fetch(key, muts, subject_start_offset: subject.start_offset))
            plan.cached_results.concat(hit)
            plan.cached_count += hit.length
            return
          end
          plan.cache_keys_by_subject[subject_id] = key
        end

        muts.each { |mutation| plan.subject_id_by_mutation[mutation.id] = subject_id }
        plan.all_mutations.concat(muts)
        plan.uncached_mutations_by_subject[subject_id] = muts
      end

      def subject_in_line_ranges?(subject, line_ranges)
        return true if line_ranges.nil? || line_ranges.empty?

        line_ranges.any? { |range| range.begin <= subject.end_line && subject.start_line <= range.end }
      end
    end
  end
end
