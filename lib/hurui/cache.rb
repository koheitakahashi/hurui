# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "securerandom"

module Hurui
  # Per-subject incremental verdict cache keyed by method source + spec files + config fingerprint.
  # Stores relative byte offsets (from method start) so edits outside the method do not bust cache.
  #
  # @api public
  class Cache
    CACHE_SCHEMA_VERSION = 3
    DEFAULT_MAX_ENTRIES = 2000

    def initialize(dir:, config:, logger: nil, max_entries: DEFAULT_MAX_ENTRIES)
      @dir = config.resolve_in_root(dir)
      @root = config.root
      @logger = logger || Logger.new(debug: config.debug?, quiet: config.quiet?)
      @max_entries = max_entries
      @config_fingerprint = build_config_fingerprint(config)
    end

    def subject_key(subject, source, spec_files)
      def_src = source.byteslice(subject.start_offset, subject.end_offset - subject.start_offset)
      spec_digests = Array(spec_files).sort.map do |sf|
        full = resolve_in_root(sf)
        File.exist?(full) ? "#{sf}:#{Digest::SHA256.file(full).hexdigest}" : sf
      end
      Digest::SHA256.hexdigest([
        @config_fingerprint,
        subject.file_path,
        subject.name,
        subject.visibility.to_s,
        subject.disabled_operators.sort.join(","),
        def_src,
        spec_digests.join("|")
      ].join("\0"))
    end

    # Returns Array<MutationResult> if cached and mutation count/signatures match, else nil.
    def fetch(key, mutations, subject_start_offset: 0)
      path = cache_path(key)
      return nil unless File.exist?(path)

      data = JSON.parse(File.read(path))
      return nil unless data["schema"] == CACHE_SCHEMA_VERSION

      entries = data["entries"]
      return nil unless entries.is_a?(Array) && entries.length == mutations.length

      probe_id = mutations.find { |mutation| mutation.operator == :method_body_raise }&.id
      mutations.zip(entries).map do |mutation, entry|
        rel_off = mutation.offset - subject_start_offset
        return nil unless entry_matches?(entry, mutation, rel_off)

        resolved_implied_by = entry["implied_by_probe"] ? probe_id : nil
        MutationResult.new(
          mutation: mutation,
          status: entry["status"].to_sym,
          duration: entry["duration"].to_f,
          killing_test: entry["killing_test"],
          examples_run: entry["examples_run"].to_i,
          error_message: entry["error_message"],
          implied_by: resolved_implied_by
        )
      end
    rescue StandardError => error
      @logger.debug("Cache fetch failed for #{key}: #{error.class}: #{error.message}")
      nil
    end

    def store(key, results, subject_start_offset: 0)
      FileUtils.mkdir_p(@dir)
      payload = {
        schema: CACHE_SCHEMA_VERSION,
        version: Hurui::VERSION,
        entries: results.map { |res| serialize_entry(res, subject_start_offset) }
      }
      tmp = "#{cache_path(key)}.tmp.#{Process.pid}.#{SecureRandom.hex(4)}"
      File.write(tmp, JSON.generate(payload))
      File.rename(tmp, cache_path(key))
    rescue StandardError => error
      FileUtils.rm_f(tmp) if tmp
      @logger.debug("Cache store failed for #{key}: #{error.class}: #{error.message}")
      nil
    end

    def clear!
      return 0 unless Dir.exist?(@dir)

      files = Dir.glob(File.join(@dir, "*.json"))
      files.each { |file| FileUtils.rm_f(file) }
      files.length
    end

    # Prunes oldest cached verdict files when the cache exceeds `max_entries`.
    def prune!(max_entries: @max_entries)
      return 0 unless max_entries&.positive? && Dir.exist?(@dir)

      files = Dir.glob(File.join(@dir, "*.json"))
      return 0 if files.length <= max_entries

      stamped = files.filter_map do |file|
        [file, File.mtime(file)]
      rescue Errno::ENOENT
        nil
      end
      return 0 if stamped.length <= max_entries

      overflow = stamped.sort_by(&:last).first(stamped.length - max_entries).map(&:first)
      overflow.each { |file| FileUtils.rm_f(file) }
      overflow.length
    end

    private

    def build_config_fingerprint(config)
      preload_path = config.effective_preload
      preload_digest = preload_path && File.exist?(preload_path) ? Digest::SHA256.file(preload_path).hexdigest : ""
      plugin_digests = config.require.sort.map { |entry| plugin_digest_for(entry) }.join(",")
      Digest::SHA256.hexdigest([
        CACHE_SCHEMA_VERSION,
        Hurui::VERSION,
        config.profile.to_s,
        config.enable_operators.sort.join(","),
        config.disable_operators.sort.join(","),
        config.skip_sites.sort.join(","),
        config.skip_heredoc_literals?.to_s,
        config.skip_uncovered?.to_s,
        config.probe_first?.to_s,
        config.stop_on_kill?.to_s,
        config.baseline?.to_s,
        config.timeout.to_s,
        config.timeout_factor.to_s,
        Mutator::Operators.custom_operator_entries.keys.sort.join(","),
        plugin_digests,
        preload_digest
      ].join("|"))
    end

    def plugin_digest_for(entry)
      target = resolve_plugin_file(entry)
      target ? "#{entry}:#{Digest::SHA256.file(target).hexdigest}" : entry
    end

    def resolve_plugin_file(entry)
      candidate = resolve_in_root(entry)
      rb_candidate = candidate.end_with?(".rb") ? candidate : "#{candidate}.rb"
      return candidate if File.file?(candidate)
      return rb_candidate if File.file?(rb_candidate)

      $LOAD_PATH.each do |lp|
        lp_candidate = File.join(lp, entry)
        lp_rb = lp_candidate.end_with?(".rb") ? lp_candidate : "#{lp_candidate}.rb"
        return lp_candidate if File.file?(lp_candidate)
        return lp_rb if File.file?(lp_rb)
      end
      nil
    end

    def entry_matches?(entry, mutation, rel_off)
      entry["op"] == mutation.operator.to_s &&
        entry["rel_off"] == rel_off &&
        entry["len"] == mutation.length &&
        entry["repl"] == mutation.replacement
    end

    def serialize_entry(result, subject_start_offset)
      mutation = result.mutation
      {
        op: mutation.operator.to_s,
        rel_off: mutation.offset - subject_start_offset,
        len: mutation.length,
        repl: mutation.replacement,
        status: result.status.to_s,
        duration: result.duration.round(4),
        killing_test: result.killing_test,
        examples_run: result.examples_run,
        error_message: result.error_message,
        implied_by_probe: !result.implied_by.nil?
      }
    end

    def resolve_in_root(path)
      PathUtils.resolve_in_root(path, root: @root)
    end

    def cache_path(key)
      File.join(@dir, "#{key}.json")
    end
  end
end
