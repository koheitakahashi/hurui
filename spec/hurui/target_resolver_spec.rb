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
      expect(described_class.new(root: dir).excluded_path?("app/models/legacy/old.rb", ["app/models/legacy"])).to be(true)
    end
  end
end
