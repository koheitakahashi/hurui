# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Hurui::Config do
  it "parses single-line, bounded, and open-ended file line ranges" do
    cfg = described_class.new(
      skip_config_file: true,
      target_files: ["lib/foo.rb:10", "lib/bar.rb:5-12", "lib/baz.rb:20-"]
    )

    expect(cfg.target_files).to eq(%w[lib/foo.rb lib/bar.rb lib/baz.rb])
    expect(cfg.line_ranges["lib/foo.rb"]).to eq([10..10])
    expect(cfg.line_ranges["lib/bar.rb"]).to eq([5..12])
    expect(cfg.line_ranges["lib/baz.rb"]).to eq([20..Float::INFINITY])
  end

  it "loads .hurui.yml and lets explicit false CLI options override config values" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, ".hurui.yml"), <<~YAML)
        profile: light
        min_score: 0.85
        preload: spec/custom_helper.rb
        baseline: true
        skip_sites:
          - logging
        spec_mappings:
          ./app/models/order.rb:
            - ./spec/requests/orders_spec.rb
      YAML

      Dir.chdir(dir) do
        cfg = described_class.new(preload: false, baseline: false)
        expect(cfg.light?).to be(true)
        expect(cfg.min_score).to eq(0.85)
        expect(cfg.effective_preload).to be_nil
        expect(cfg.baseline?).to be(false)
        expect(cfg.skip_sites).to eq(["logging"])
        expect(cfg.spec_mappings).to eq("app/models/order.rb" => ["spec/requests/orders_spec.rb"])
      end
    end
  end

  it "raises Hurui::Error on invalid format, invalid profile, or malformed YAML" do
    expect do
      described_class.new(skip_config_file: true, format: :xml)
    end.to raise_error(Hurui::Error, /Invalid format/)

    expect do
      described_class.new(skip_config_file: true, profile: :ultra)
    end.to raise_error(Hurui::Error, /Invalid profile/)

    Dir.mktmpdir do |dir|
      File.write(File.join(dir, ".hurui.yml"), "profile: [unterminated")
      Dir.chdir(dir) do
        expect { described_class.new }.to raise_error(Hurui::Error, /Invalid YAML/)
      end
    end
  end

  it "matches subjects against all --target selector forms" do
    source = <<~RUBY
      module Billing
        class Invoice
          def total; 1; end
          def self.build; 2; end
        end
      end
    RUBY
    subjects = Hurui::SubjectExtractor.extract("app/services/billing/invoice.rb", source)
    inst = subjects.find { |subject| subject.method_name == "total" }
    sing = subjects.find { |subject| subject.method_name == "build" }

    expect(described_class.new(skip_config_file: true, target: "Billing::Invoice#total").subject_matches_target?(inst)).to be(true)
    expect(described_class.new(skip_config_file: true, target: "Billing::Invoice#total").subject_matches_target?(sing)).to be(false)
    expect(described_class.new(skip_config_file: true, target: "Billing::Invoice#").subject_matches_target?(inst)).to be(true)
    expect(described_class.new(skip_config_file: true, target: "Billing::Invoice#").subject_matches_target?(sing)).to be(false)
    expect(described_class.new(skip_config_file: true, target: "Billing::Invoice.").subject_matches_target?(sing)).to be(true)
    expect(described_class.new(skip_config_file: true, target: "Billing::Invoice.").subject_matches_target?(inst)).to be(false)
    expect(described_class.new(skip_config_file: true, target: "Billing*").subject_matches_target?(inst)).to be(true)
    expect(described_class.new(skip_config_file: true, target: "source:app/services/**/*.rb").subject_matches_target?(inst)).to be(true)
    expect(described_class.new(skip_config_file: true, target: "source:app/models/**/*.rb").subject_matches_target?(inst)).to be(false)
  end

  it "computes fixed and adaptive timeouts with contention clamping" do
    fixed = described_class.new(skip_config_file: true, timeout: 12.5)
    expect(fixed.effective_timeout(0.5, worker_count: 4)).to eq(12.5)

    adaptive = described_class.new(
      skip_config_file: true,
      timeout_factor: 10.0,
      timeout_floor: 5.0,
      timeout_ceiling: 30.0
    )
    expect(adaptive.effective_timeout(0.1, worker_count: 1)).to eq(5.0)
    expect(adaptive.effective_timeout(1.5, worker_count: 1)).to eq(15.0)
    expect(adaptive.effective_timeout(10.0, worker_count: 4)).to eq(30.0)
  end

  it "excludes matching target files and line ranges via glob or directory prefix" do
    cfg = described_class.new(
      skip_config_file: true,
      target_files: [
        "app/models/order.rb:10-20",
        "app/models/legacy/old_order.rb:5",
        "app/services/generated_client.rb"
      ],
      exclude: ["app/models/legacy", "**/*_client.rb"]
    )

    expect(cfg.target_files).to eq(["app/models/order.rb"])
    expect(cfg.line_ranges.keys).to eq(["app/models/order.rb"])
    expect(cfg.excluded_path?("app/models/legacy/foo.rb")).to be(true)
    expect(cfg.excluded_path?("app/models/order.rb")).to be(false)
  end

  it "loads an explicit config_file and raises Hurui::Error if missing" do
    Dir.mktmpdir do |dir|
      custom = File.join(dir, "ci.yml")
      File.write(custom, "profile: light\nformat: github\nmin_score: 0.9\n")

      cfg = described_class.new(config_file: custom)
      expect(cfg.light?).to be(true)
      expect(cfg.github?).to be(true)
      expect(cfg.min_score).to eq(0.9)

      expect do
        described_class.new(config_file: File.join(dir, "missing.yml"))
      end.to raise_error(Hurui::Error, /Config file not found/)
    end
  end
end
