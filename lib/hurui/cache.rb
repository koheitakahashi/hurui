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

      mutations.zip(entries).map do |m, e|
        return nil unless e["op"] == m.operator.to_s && e["off"] == m.offset && e["len"] == m.length && e["repl"] == m.replacement

        MutationResult.new(
          mutation: m,
          status: e["status"].to_sym,
          duration: e["duration"].to_f,
          killing_test: e["killing_test"],
          examples_run: e["examples_run"].to_i,
          error_message: e["error_message"],
          implied_by: e["implied_by"]
        )
      end
    rescue StandardError
      nil
    end

    def store(key, results)
      FileUtils.mkdir_p(@dir)
      payload = {
        version: Hurui::VERSION,
        entries: results.map do |r|
          m = r.mutation
          {
            op: m.operator.to_s,
            off: m.offset,
            len: m.length,
            repl: m.replacement,
            status: r.status.to_s,
            duration: r.duration.round(4),
            killing_test: r.killing_test,
            examples_run: r.examples_run,
            error_message: r.error_message,
            implied_by: r.implied_by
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
