# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"

module Hurui
  # Per-subject incremental verdict cache keyed by method source + spec files + config fingerprint.
  class Cache
    def initialize(dir:, config:)
      @dir = dir
      @config_fingerprint = Digest::SHA256.hexdigest([
        Hurui::VERSION,
        config.profile.to_s,
        config.skip_sites.sort.join(","),
        config.skip_heredoc_literals?.to_s,
        config.skip_uncovered?.to_s,
        config.probe_first?.to_s
      ].join("|"))
    end

    def subject_key(subject, source, spec_files)
      def_src = source.byteslice(subject.start_offset, subject.end_offset - subject.start_offset)
      spec_digests = Array(spec_files).sort.map do |sf|
        File.exist?(sf) ? "#{sf}:#{Digest::SHA256.file(sf).hexdigest}" : sf
      end
      Digest::SHA256.hexdigest([
        @config_fingerprint,
        subject.file_path,
        subject.name,
        def_src,
        spec_digests.join("|")
      ].join("\0"))
    end

    # Returns Array<MutationResult> if cached and mutation count/signatures match, else nil.
    def fetch(key, mutations)
      path = cache_path(key)
      return nil unless File.exist?(path)

      data = JSON.parse(File.read(path))
      entries = data["entries"]
      return nil unless entries.is_a?(Array) && entries.length == mutations.length

      mutations.zip(entries).map do |mutation, entry|
        return nil unless entry["op"] == mutation.operator.to_s && entry["off"] == mutation.offset && entry["len"] == mutation.length && entry["repl"] == mutation.replacement

        MutationResult.new(
          mutation: mutation,
          status: entry["status"].to_sym,
          duration: entry["duration"].to_f,
          killing_test: entry["killing_test"],
          examples_run: entry["examples_run"].to_i,
          error_message: entry["error_message"],
          implied_by: entry["implied_by"]
        )
      end
    rescue StandardError
      nil
    end

    def store(key, results)
      FileUtils.mkdir_p(@dir)
      payload = {
        version: Hurui::VERSION,
        entries: results.map do |result|
          mutation = result.mutation
          {
            op: mutation.operator.to_s,
            off: mutation.offset,
            len: mutation.length,
            repl: mutation.replacement,
            status: result.status.to_s,
            duration: result.duration.round(4),
            killing_test: result.killing_test,
            examples_run: result.examples_run,
            error_message: result.error_message,
            implied_by: result.implied_by
          }
        end
      }
      tmp = "#{cache_path(key)}.tmp.#{Process.pid}"
      File.write(tmp, JSON.generate(payload))
      File.rename(tmp, cache_path(key))
    rescue StandardError
      nil
    end

    private

    def cache_path(key)
      File.join(@dir, "#{key}.json")
    end
  end
end
