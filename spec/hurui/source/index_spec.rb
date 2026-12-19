# frozen_string_literal: true

require "spec_helper"

RSpec.describe Hurui::Source::Index do
  let(:source) do
    <<~RUBY
      class Calc
        def add(a, b)
          a + b
        end
      end
    RUBY
  end

  subject(:index) { described_class.new(source) }

  it "maps byte offsets to 1-based line numbers in O(log L)" do
    expect(index.line_for_offset(0)).to eq(1)
    plus_off = source.byteindex("+")
    expect(index.line_for_offset(plus_off)).to eq(3)
    expect(index.line_text(1)).to eq("class Calc\n")
    expect(index.line_text(3)).to eq("    a + b\n")
    expect(index.line_text(0)).to eq("")
    expect(index.line_text(99)).to eq("")
  end

  it "computes line ranges accurately for single-line and multi-line spans" do
    plus_off = source.byteindex("+")
    expect(index.line_range(plus_off, 1)).to eq([3, 3])

    def_off = source.byteindex("def add")
    end_off = source.byteindex("  end") + 5
    expect(index.line_range(def_off, end_off - def_off)).to eq([2, 4])
  end

  it "produces clean splice diffs without full-file materialization" do
    plus_off = source.byteindex("+")
    diff = index.splice_diff(plus_off, 1, "-")
    expect(diff).to eq("-     a + b\n+     a - b")
  end

  it "preserves non-UTF-8 source encodings across file reading, diffs, and multi-statement Schemata compilation" do
    require "tmpdir"
    euc_src = "# encoding: EUC-JP\nclass EucGreeter\n  def greet(flag)\n    prefix = flag ? \"こんにちは\" : \"こんばんは\"\n    prefix + \"!\"\n  end\nend\n".encode(Encoding::EUC_JP)
    euc_index = described_class.new(euc_src)
    str_off = euc_src.byteindex('"')
    str_len = euc_src.byteslice(str_off..).byteindex('"', 1) + 1
    diff = euc_index.splice_diff(str_off, str_len, '""')
    expect(diff.encoding).to eq(Encoding::EUC_JP)
    expect(diff).to include('""'.encode(Encoding::EUC_JP))

    subjects = Hurui::Source::SubjectExtractor.extract("lib/euc_greeter.rb", euc_src, source_index: euc_index)
    muts = Hurui::Mutator.generate(subjects.first, euc_src, source_index: euc_index)
    plan = Hurui::Schemata.build(source: euc_src, subjects: subjects, mutations: muts)
    expect(plan.compiled_methods).not_to be_empty
    expect(plan.compiled_methods.first.source.encoding).to eq(Encoding::EUC_JP)

    Dir.mktmpdir do |dir|
      file_path = File.join(dir, "euc_greeter.rb")
      File.binwrite(file_path, euc_src)
      read_back = Hurui::Source::Splice.read_ruby_file(file_path)
      expect(read_back.encoding).to eq(Encoding::EUC_JP)
      expect(Hurui.subjects(file_path).map(&:name)).to eq(["EucGreeter#greet"])
    end
  end
end
