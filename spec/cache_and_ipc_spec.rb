# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "stringio"
require "tmpdir"

RSpec.describe "Phase 1 Cache, IPC, and signal safety" do
  describe Hurui::Cache do
    it "invalidates subject cache keys when disabled_operators, visibility, or required plugin content changes" do
      Dir.mktmpdir do |dir|
        plugin = File.join(dir, "plugin.rb")
        File.write(plugin, "# v1\n")
        spec_file = File.join(dir, "sample_spec.rb")
        File.write(spec_file, "RSpec.describe 'x' {}\n")

        src_plain = "class Demo\n  def calc(val)\n    val + 1\n  end\nend\n"
        src_disabled = "class Demo\n  # hurui:disable arithmetic_operator\n  def calc(val)\n    val + 1\n  end\nend\n"
        src_private = "class Demo\n  private\n  def calc(val)\n    val + 1\n  end\nend\n"

        subj_plain = Hurui::SubjectExtractor.extract("lib/demo.rb", src_plain).first
        subj_disabled = Hurui::SubjectExtractor.extract("lib/demo.rb", src_disabled).first
        subj_private = Hurui::SubjectExtractor.extract("lib/demo.rb", src_private).first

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
        idx = Hurui::SourceIndex.new(src)
        subj = Hurui::SubjectExtractor.extract("lib/demo.rb", src, source_index: idx).first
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
  end

  describe Hurui::IPC do
    it "rejects oversized or corrupt frames with IPC::FrameError" do
      oversized = StringIO.new([Hurui::IPC::MAX_FRAME_BYTES + 1].pack("N"))
      expect { described_class.read_frame(oversized) }.to raise_error(Hurui::IPC::FrameError, /exceeds limit/)

      corrupt_body = "not valid marshal"
      corrupt = StringIO.new([corrupt_body.bytesize].pack("N") + corrupt_body)
      expect { described_class.read_frame(corrupt) }.to raise_error(Hurui::IPC::FrameError, /Corrupt IPC frame/)
    end
  end

  describe Hurui::Rspec::ExampleExecutor do
    it "re-raises Interrupt rather than treating signals as test failures" do
      executor = described_class.new
      fake_group = Class.new
      fake_example = Object.new
      fake_example.define_singleton_method(:metadata) { {} }
      fake_example.define_singleton_method(:execution_result) { nil }
      fake_example.define_singleton_method(:run) { |_inst, _rep| raise Interrupt, "ctrl-c" }

      entry = Hurui::RspecRunner::ExampleEntry.new(
        index: 0, id: "spec[1:1]", example: fake_example, group: fake_group,
        spec_file: "spec/demo_spec.rb", has_context_hooks: false
      )

      expect { executor.run_example(entry) }.to raise_error(Interrupt)

      stack_example = Object.new
      stack_example.define_singleton_method(:metadata) { {} }
      stack_example.define_singleton_method(:execution_result) { nil }
      stack_example.define_singleton_method(:run) { |_inst, _rep| raise SystemStackError, "stack level too deep" }
      stack_entry = Hurui::RspecRunner::ExampleEntry.new(
        index: 1, id: "spec[1:2]", example: stack_example, group: fake_group,
        spec_file: "spec/demo_spec.rb", has_context_hooks: false
      )
      passed, exc = executor.run_example(stack_entry)
      expect(passed).to be(false)
      expect(exc).to be_a(SystemStackError)
    end
  end
end
