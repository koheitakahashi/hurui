# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "tmpdir"

RSpec.describe Hurui::Cache do
  it "invalidates subject cache keys when disabled_operators, visibility, or required plugin content changes" do
    Dir.mktmpdir do |dir|
      plugin = File.join(dir, "plugin.rb")
      File.write(plugin, "# v1\n")
      spec_file = File.join(dir, "sample_spec.rb")
      File.write(spec_file, "RSpec.describe 'x' {}\n")

      src_plain = "class Demo\n  def calc(val)\n    val + 1\n  end\nend\n"
      src_disabled = "class Demo\n  # hurui:disable arithmetic_operator\n  def calc(val)\n    val + 1\n  end\nend\n"
      src_private = "class Demo\n  private\n  def calc(val)\n    val + 1\n  end\nend\n"

      subj_plain = Hurui::Source::SubjectExtractor.extract("lib/demo.rb", src_plain).first
      subj_disabled = Hurui::Source::SubjectExtractor.extract("lib/demo.rb", src_disabled).first
      subj_private = Hurui::Source::SubjectExtractor.extract("lib/demo.rb", src_private).first

      cfg_v1 = Hurui::Config.new(root: dir, require: [plugin])
      cache_v1 = described_class.new(dir: File.join(dir, "cache"), config: cfg_v1)

      key_plain = cache_v1.subject_key(subj_plain, src_plain, [spec_file])
      key_disabled = cache_v1.subject_key(subj_disabled, src_disabled, [spec_file])
      key_private = cache_v1.subject_key(subj_private, src_private, [spec_file])

      expect(key_plain).not_to eq(key_disabled)
      expect(key_plain).not_to eq(key_private)

      File.write(plugin, "# v2 modified\n")
      cache_v2 = described_class.new(dir: File.join(dir, "cache"), config: cfg_v1)
      expect(cache_v2.subject_key(subj_plain, src_plain, [spec_file])).not_to eq(key_plain)
    end
  end

  it "remaps implied_by to the current run's probe mutation ID on cache hit" do
    Dir.mktmpdir do |dir|
      src = "class Demo\n  def calc(val)\n    val + 1\n  end\nend\n"
      idx = Hurui::Source::Index.new(src)
      subj = Hurui::Source::SubjectExtractor.extract("lib/demo.rb", src, source_index: idx).first
      muts_run1 = Hurui::Mutator.generate(subj, src, source_index: idx, probe_first: true, id_counter: [0])
      muts_run2 = Hurui::Mutator.generate(subj, src, source_index: idx, probe_first: true, id_counter: [100])

      probe1 = muts_run1.find { |mut| mut.operator == :method_body_raise }
      probe2 = muts_run2.find { |mut| mut.operator == :method_body_raise }

      results_run1 = muts_run1.map do |mut|
        Hurui::MutationResult.new(
          mutation: mut,
          status: :survived,
          implied_by: mut.id == probe1.id ? nil : probe1.id
        )
      end

      cfg = Hurui::Config.new(root: dir, mutation: { probe_first: true })
      cache = described_class.new(dir: File.join(dir, "cache"), config: cfg)
      key = cache.subject_key(subj, src, [])
      cache.store(key, results_run1, subject_start_offset: subj.start_offset)

      restored = cache.fetch(key, muts_run2, subject_start_offset: subj.start_offset)
      expect(restored).not_to be_nil
      non_probe = restored.reject { |res| res.mutation.operator == :method_body_raise }
      expect(non_probe.map(&:implied_by).uniq).to eq([probe2.id])
    end
  end

  it "returns nil cleanly on corrupt JSON, mismatched schema version, or mutation count drift" do
    Dir.mktmpdir do |dir|
      src = "class Demo\n  def calc(val)\n    val + 1\n  end\nend\n"
      idx = Hurui::Source::Index.new(src)
      subj = Hurui::Source::SubjectExtractor.extract("lib/demo.rb", src, source_index: idx).first
      muts = Hurui::Mutator.generate(subj, src, source_index: idx, id_counter: [0])

      cache_dir = File.join(dir, "cache")
      FileUtils.mkdir_p(cache_dir)
      cfg = Hurui::Config.new(root: dir)
      cache = described_class.new(dir: cache_dir, config: cfg)

      File.write(File.join(cache_dir, "corrupt_key.json"), "{not valid json")
      expect(cache.fetch("corrupt_key", muts, subject_start_offset: subj.start_offset)).to be_nil

      File.write(File.join(cache_dir, "old_schema.json"), JSON.generate({ schema: 1, entries: [] }))
      expect(cache.fetch("old_schema", muts, subject_start_offset: subj.start_offset)).to be_nil

      File.write(File.join(cache_dir, "wrong_len.json"), JSON.generate({ schema: described_class::CACHE_SCHEMA_VERSION, entries: [] }))
      expect(cache.fetch("wrong_len", muts, subject_start_offset: subj.start_offset)).to be_nil
    end
  end
end
