# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Hurui::Integration::Rspec::CoverageTracker do
  it "records line diffs and resolves covering examples including fallback to preceding instrumented lines" do
    Dir.mktmpdir do |dir|
      file_path = File.join(dir, "sample.rb")
      File.write(file_path, "class Sample\n  def calc(val)\n    val +\n      1\n  end\nend\n")
      canonical = File.realpath(file_path)

      tracker = described_class.new(subject_line_ranges: { [file_path, "Sample#calc"] => 2..5 })
      tracker.import_state!(line_coverage: {}, instrumented_lines: {}, coverage_available: true)

      before_snap = { canonical => [0, 0, 0, nil, 0, 0] }
      after_snap = { canonical => [0, 0, 1, nil, 0, 0] }
      tracker.record_diff(7, [canonical], before_snap, after_snap)

      direct_mut = Hurui::Mutation.new(
        id: 1, file_path: file_path, subject_name: "Sample#calc", operator: :arithmetic_operator,
        offset: 0, length: 1, replacement: "-", line: 3, end_line: 3, whole_body: false
      )
      cont_mut = Hurui::Mutation.new(
        id: 2, file_path: file_path, subject_name: "Sample#calc", operator: :integer_literal,
        offset: 0, length: 1, replacement: "0", line: 4, end_line: 4, whole_body: false
      )

      expect(tracker.covering_examples_for(direct_mut, { 7 => true })).to eq([7])
      expect(tracker.covering_examples_for(cont_mut, { 7 => true })).to eq([7])
      expect(tracker.covering_examples_for(direct_mut, { 99 => true })).to eq([])
    end
  end

  it "falls back to resolved spec examples for Ruby 3+ endless methods when line coverage does not increment" do
    Dir.mktmpdir do |dir|
      file_path = File.join(dir, "endless.rb")
      File.write(file_path, "class EndlessDemo\n  def positive?(val) = val > 0\nend\n")
      canonical = File.realpath(file_path)

      tracker = described_class.new(subject_line_ranges: { [file_path, "EndlessDemo#positive?"] => 2..2 })
      tracker.import_state!(line_coverage: {}, instrumented_lines: {}, coverage_available: true)

      before_snap = { canonical => [1, 1, nil] }
      after_snap = { canonical => [1, 1, nil] }
      tracker.record_diff(3, [canonical], before_snap, after_snap)

      mut = Hurui::Mutation.new(
        id: 1, file_path: file_path, subject_name: "EndlessDemo#positive?", operator: :comparison_operator,
        offset: 0, length: 1, replacement: ">=", line: 2, end_line: 2, whole_body: false
      )
      expect(tracker.covering_examples_for(mut, { 3 => true })).to eq([3])
    end
  end
end
