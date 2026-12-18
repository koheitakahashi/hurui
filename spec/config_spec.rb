# frozen_string_literal: true

require "spec_helper"
require "fileutils"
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
    inst = subjects.find { |subj| subj.method_name == "total" }
    sing = subjects.find { |subj| subj.method_name == "build" }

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
      end.to raise_error(Hurui::ConfigurationError, /Config file not found/)
    end
  end

  it "validates unknown keys, skip_sites, operators, numeric bounds, and non-Hash YAML" do
    expect { described_class.new(skip_config_file: true, unknown_option: 1) }
      .to raise_error(Hurui::ConfigurationError, /Unknown configuration key/)
    expect { described_class.new(skip_config_file: true, skip_sites: ["typo_site"]) }
      .to raise_error(Hurui::ConfigurationError, /Invalid skip_sites/)
    expect { described_class.new(skip_config_file: true, disable_operators: [:not_an_op]) }
      .to raise_error(Hurui::ConfigurationError, /Unknown mutation operator/)
    expect { described_class.new(skip_config_file: true, min_score: 85) }
      .to raise_error(Hurui::ConfigurationError, /between 0.0 and 1.0/)
    expect { described_class.new(skip_config_file: true, fail_fast: 0) }
      .to raise_error(Hurui::ConfigurationError, /fail_fast/)
    expect { described_class.new(skip_config_file: true, jobs: 0) }
      .to raise_error(Hurui::ConfigurationError, /jobs/)
    expect { described_class.new(skip_config_file: true, timeout: -1) }
      .to raise_error(Hurui::ConfigurationError, /timeout/)
    expect { described_class.new(skip_config_file: true, timeout_floor: 80, timeout_ceiling: 30) }
      .to raise_error(Hurui::ConfigurationError, /timeout_floor/)

    Dir.mktmpdir do |dir|
      bad_yaml = File.join(dir, "bad.yml")
      File.write(bad_yaml, "- item1\n- item2\n")
      expect { described_class.new(config_file: bad_yaml) }
        .to raise_error(Hurui::ConfigurationError, /expected a YAML mapping/)
    end
  end

  it "supports additive exclude/skip_sites, fallback_full_suite alias, repeatable targets, root, and NO_COLOR" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      File.write(File.join(dir, "lib/a.rb"), "class A; end\n")
      File.write(File.join(dir, "lib/b.rb"), "class B; end\n")
      File.write(File.join(dir, ".hurui.yml"), <<~YAML)
        exclude:
          - lib/a.rb
        skip_sites:
          - logging
        fallback_full_suite: true
      YAML

      cfg = described_class.new(
        root: dir,
        target_files: ["lib"],
        exclude: ["lib/b.rb"],
        skip_sites: ["requires"],
        target: ["Foo#a", "Bar#b"]
      )

      expect(cfg.target_files).to eq([])
      expect(cfg.exclude).to eq(["lib/a.rb", "lib/b.rb"])
      expect(cfg.skip_sites).to eq(%w[logging requires])
      expect(cfg.fallback_to_full_suite?).to be(true)
      expect(cfg.targets).to eq(["Foo#a", "Bar#b"])
      expect(cfg.color?(io: nil)).to be(false)
      expect(described_class.new(skip_config_file: true, color: true).color?(io: nil)).to be(true)
    end
  end

  it "ignores null YAML values, lets --no-include-killed override YAML verbose: true, and honors YAML root:" do
    Dir.mktmpdir do |dir|
      sub = File.join(dir, "project")
      FileUtils.mkdir_p(File.join(sub, "lib"))
      File.write(File.join(sub, "lib/sample.rb"), "class Sample; end\n")
      yaml_path = File.join(dir, "hurui.yml")
      File.write(yaml_path, <<~YAML)
        root: #{sub}
        format: null
        profile: null
        verbose: true
      YAML

      cfg = described_class.new(config_file: yaml_path, include_killed: false, target_files: ["lib"])
      expect(cfg.format).to eq(:text)
      expect(cfg.profile).to eq(:default)
      expect(cfg.include_killed?).to be(false)
      expect(cfg.verbose?).to be(false)
      expect(cfg.target_files).to eq(["lib/sample.rb"])
    end
  end
end
