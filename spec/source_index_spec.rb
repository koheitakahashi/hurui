# frozen_string_literal: true

require "spec_helper"

RSpec.describe Hurui::SourceIndex do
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
end
