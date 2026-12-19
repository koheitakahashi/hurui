# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

RSpec.describe Hurui::TargetResolver do
  it "expands directories, parses single/bounded/open line ranges, and applies exclude patterns" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "app/models/legacy"))
      File.write(File.join(dir, "app/models/order.rb"), "class Order; end\n")
      File.write(File.join(dir, "app/models/legacy/old.rb"), "class Old; end\n")

      result = described_class.resolve(
        entries: ["app/models", "app/models/order.rb:3", "app/models/order.rb:5-10", "app/models/order.rb:20-"],
        exclude: ["app/models/legacy/**"],
        root: dir
      )

      expect(result.target_files).to eq(["app/models/order.rb"])
      expect(result.line_ranges["app/models/order.rb"]).to eq([3..3, 5..10, 20..Float::INFINITY])
      expect(described_class.excluded_path?("app/models/legacy/old.rb", ["app/models/legacy"])).to be(true)
      expect(described_class.new(root: dir).excluded_path?("app/models/legacy/old.rb", ["app/models/legacy"])).to be(true)
    end
  end

  it "matches subjects via class-level subject_matches? and subject_matches_any?" do
    inst_subject = Hurui::Subject.new(
      file_path: "app/models/order.rb",
      namespace: "Order",
      method_name: "total",
      singleton: false,
      visibility: :public,
      start_line: 2,
      end_line: 4
    )
    class_subject = Hurui::Subject.new(
      file_path: "app/models/order.rb",
      namespace: "Order",
      method_name: "build",
      singleton: true,
      visibility: :public,
      start_line: 6,
      end_line: 8
    )

    expect(described_class.subject_matches?(inst_subject, "Order#total")).to be(true)
    expect(described_class.subject_matches?(inst_subject, "Order#")).to be(true)
    expect(described_class.subject_matches?(inst_subject, "Order.")).to be(false)
    expect(described_class.subject_matches?(class_subject, "Order.")).to be(true)
    expect(described_class.subject_matches?(inst_subject, "source:app/models/*.rb")).to be(true)
    expect(described_class.subject_matches_any?(inst_subject, [])).to be(true)
    expect(described_class.subject_matches_any?(inst_subject, ["Other#foo", "Ord*"])).to be(true)
  end
end
