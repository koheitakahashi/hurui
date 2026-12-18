# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

RSpec.describe Hurui::Config do
  it "keeps Config.new pure (no implicit .hurui.yml or Git/FS I/O) and resolves targets via #resolve_targets" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, ".hurui.yml"), "profile: light\n")

      Dir.chdir(dir) do
        cfg = described_class.new(
          target_files: ["lib/foo.rb:10", "lib/bar.rb:5-12", "lib/baz.rb:20-"],
          since: nil
        )
        expect(cfg.profile).to eq(:default)
        expect(cfg.target_files).to eq(["lib/foo.rb:10", "lib/bar.rb:5-12", "lib/baz.rb:20-"])
        expect(cfg.target_files).to be_frozen
        expect(cfg.exclude).to be_frozen
        expect(cfg.spec_mappings).to be_frozen

        resolved = cfg.resolve_targets
        expect(resolved.target_files).to eq(%w[lib/foo.rb lib/bar.rb lib/baz.rb])
        expect(resolved.line_ranges["lib/foo.rb"]).to eq([10..10])
        expect(resolved.line_ranges["lib/bar.rb"]).to eq([5..12])
        expect(resolved.line_ranges["lib/baz.rb"]).to eq([20..Float::INFINITY])
      end
    end
  end

  it "supports #with for immutable derived configs and #to_h serialization" do
    base = described_class.new(profile: :default, min_score: 0.5, targets: ["Foo#bar"])
    derived = base.with(profile: :light, min_score: 0.85)

    expect(base.profile).to eq(:default)
    expect(base.min_score).to eq(0.5)
    expect(derived.profile).to eq(:light)
    expect(derived.min_score).to eq(0.85)
    expect(derived.targets).to eq(["Foo#bar"])
    expect(derived.to_h[:min_score]).to eq(0.85)

    multi = described_class.new(formats: ["text", "html:tmp/report.html"])
    overridden = multi.with(format: :json)
    expect(overridden.format).to eq(:json)
    expect(overridden.formats).to be_nil

    expect { described_class.new(formats: ["json:a.json"], output: "b.json") }
      .to raise_error(Hurui::ConfigurationError, /Cannot combine --output/)
    expect { described_class.new(formats: %w[text json], output: "out.txt") }
      .to raise_error(Hurui::ConfigurationError, /Cannot combine --output/)
  end

  it "loads .hurui.yml via Config.load (including YAML anchors) and lets explicit false CLI options override config values" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, ".hurui.yml"), <<~YAML)
        profile: light
        min_score: 0.85
        preload: spec/custom_helper.rb
        baseline: true
        skip_sites:
          - logging
        spec_mappings:
          ./app/models/order.rb: &order_specs
            - ./spec/requests/orders_spec.rb
          ./app/models/order_item.rb: *order_specs
      YAML

      Dir.chdir(dir) do
        cfg = described_class.load(preload: false, baseline: false)
        expect(cfg.light?).to be(true)
        expect(cfg.min_score).to eq(0.85)
        expect(cfg.effective_preload).to be_nil
        expect(cfg.baseline?).to be(false)
        expect(cfg.skip_sites).to eq([:logging])
        expect(cfg.spec_mappings).to eq(
          "app/models/order.rb" => ["spec/requests/orders_spec.rb"],
          "app/models/order_item.rb" => ["spec/requests/orders_spec.rb"]
        )
      end
    end
  end

  it "raises ConfigurationError on invalid format, invalid profile, malformed YAML, or conflicting YAML aliases" do
    expect { described_class.new(format: :xml) }.to raise_error(Hurui::ConfigurationError, /Invalid format/)
    expect { described_class.new(profile: :ultra) }.to raise_error(Hurui::ConfigurationError, /Invalid profile/)

    Dir.mktmpdir do |dir|
      File.write(File.join(dir, ".hurui.yml"), "profile: [unterminated")
      Dir.chdir(dir) do
        expect { described_class.load }.to raise_error(Hurui::ConfigurationError, /Invalid YAML/)
      end

      conflict = File.join(dir, "conflict.yml")
      File.write(conflict, "verbose: true\ninclude_killed: false\n")
      expect { described_class.load(config_file: conflict) }
        .to raise_error(Hurui::ConfigurationError, /Conflicting keys/)
    end
  end

  it "strictly validates option types (numbers, integers, symbols, booleans, color, spec_mappings)" do
    expect { described_class.new(min_score: "abc") }.to raise_error(Hurui::ConfigurationError, /Invalid min_score/)
    expect { described_class.new(min_score: Float::NAN) }.to raise_error(Hurui::ConfigurationError, /Invalid min_score/)
    expect { described_class.new(min_score: Float::INFINITY) }.to raise_error(Hurui::ConfigurationError, /Invalid min_score/)
    expect { described_class.new(timeout: Float::INFINITY) }.to raise_error(Hurui::ConfigurationError, /Invalid timeout/)
    expect { described_class.new(jobs: "2foo") }.to raise_error(Hurui::ConfigurationError, /Invalid jobs/)
    expect { described_class.new(fail_fast: true) }.to raise_error(Hurui::ConfigurationError, /Invalid fail_fast/)
    expect { described_class.new(format: 123) }.to raise_error(Hurui::ConfigurationError, /Invalid format/)
    expect { described_class.new(profile: 123) }.to raise_error(Hurui::ConfigurationError, /Invalid profile/)
    expect { described_class.new(color: "invalid") }.to raise_error(Hurui::ConfigurationError, /Invalid color/)
    expect { described_class.new(spec_mappings: ["not_a_hash"]) }.to raise_error(Hurui::ConfigurationError, /Invalid spec_mappings/)
    expect { described_class.new(baseline: "yes") }.to raise_error(Hurui::ConfigurationError, /Invalid baseline/)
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

    expect(described_class.new(target: "Billing::Invoice#total").subject_matches_target?(inst)).to be(true)
    expect(described_class.new(target: "Billing::Invoice#total").subject_matches_target?(sing)).to be(false)
    expect(described_class.new(targets: ["Billing::Invoice#"]).subject_matches_target?(inst)).to be(true)
    expect(described_class.new(targets: ["Billing::Invoice#"]).subject_matches_target?(sing)).to be(false)
    expect(described_class.new(targets: ["Billing::Invoice."]).subject_matches_target?(sing)).to be(true)
    expect(described_class.new(targets: ["Billing::Invoice."]).subject_matches_target?(inst)).to be(false)
    expect(described_class.new(targets: ["Billing*"]).subject_matches_target?(inst)).to be(true)
    expect(described_class.new(targets: ["source:app/services/**/*.rb"]).subject_matches_target?(inst)).to be(true)
    expect(described_class.new(targets: ["source:app/models/**/*.rb"]).subject_matches_target?(inst)).to be(false)
  end

  it "computes fixed and adaptive timeouts with contention clamping" do
    fixed = described_class.new(timeout: 12.5)
    expect(fixed.effective_timeout(0.5, worker_count: 4)).to eq(12.5)

    adaptive = described_class.new(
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
      target_files: [
        "app/models/order.rb:10-20",
        "app/models/legacy/old_order.rb:5",
        "app/services/generated_client.rb"
      ],
      exclude: ["app/models/legacy", "**/*_client.rb"]
    )

    resolved = cfg.resolve_targets
    expect(resolved.target_files).to eq(["app/models/order.rb"])
    expect(resolved.line_ranges.keys).to eq(["app/models/order.rb"])
    expect(cfg.excluded_path?("app/models/legacy/foo.rb")).to be(true)
    expect(cfg.excluded_path?("app/models/order.rb")).to be(false)
  end

  it "loads an explicit config_file via Config.load and raises ConfigurationError if missing" do
    Dir.mktmpdir do |dir|
      custom = File.join(dir, "ci.yml")
      File.write(custom, "profile: light\nformat: github\nmin_score: 0.9\n")

      cfg = described_class.load(config_file: custom)
      expect(cfg.light?).to be(true)
      expect(cfg.github?).to be(true)
      expect(cfg.min_score).to eq(0.9)

      expect do
        described_class.load(config_file: File.join(dir, "missing.yml"))
      end.to raise_error(Hurui::ConfigurationError, /Config file not found/)
    end
  end

  it "validates unknown keys, skip_sites, operators, numeric bounds, and non-Hash YAML" do
    expect { described_class.new(unknown_option: 1) }
      .to raise_error(Hurui::ConfigurationError, /Unknown configuration key/)
    expect { described_class.new(skip_sites: ["typo_site"]) }
      .to raise_error(Hurui::ConfigurationError, /Invalid skip_sites/)
    expect { described_class.new(disable_operators: [:not_an_op]) }
      .to raise_error(Hurui::ConfigurationError, /Unknown mutation operator/)
    expect { described_class.new(min_score: 85) }
      .to raise_error(Hurui::ConfigurationError, /between 0.0 and 1.0/)
    expect { described_class.new(fail_fast: 0) }
      .to raise_error(Hurui::ConfigurationError, /fail_fast/)
    expect { described_class.new(jobs: 0) }
      .to raise_error(Hurui::ConfigurationError, /jobs/)
    expect { described_class.new(timeout: -1) }
      .to raise_error(Hurui::ConfigurationError, /timeout/)
    expect { described_class.new(timeout_floor: 80, timeout_ceiling: 30) }
      .to raise_error(Hurui::ConfigurationError, /timeout_floor/)

    Dir.mktmpdir do |dir|
      bad_yaml = File.join(dir, "bad.yml")
      File.write(bad_yaml, "- item1\n- item2\n")
      expect { described_class.load(config_file: bad_yaml) }
        .to raise_error(Hurui::ConfigurationError, /expected a YAML mapping/)
    end
  end

  it "supports additive exclude/skip_sites/disable_operators, fallback_full_suite alias, repeatable targets, root, and NO_COLOR" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      File.write(File.join(dir, "lib/a.rb"), "class A; end\n")
      File.write(File.join(dir, "lib/b.rb"), "class B; end\n")
      File.write(File.join(dir, ".hurui.yml"), <<~YAML)
        exclude:
          - lib/a.rb
        skip_sites:
          - logging
        disable_operators:
          - symbol_literal
        fallback_full_suite: true
      YAML

      cfg = described_class.load(
        root: dir,
        target_files: ["lib"],
        exclude: ["lib/b.rb"],
        skip_sites: [:requires],
        disable_operators: [:call_to_nil],
        targets: ["Foo#a", "Bar#b"]
      )

      expect(cfg.resolve_targets.target_files).to eq([])
      expect(cfg.exclude).to eq(["lib/a.rb", "lib/b.rb"])
      expect(cfg.skip_sites).to eq(%i[logging requires])
      expect(cfg.disable_operators).to eq(%i[symbol_literal call_to_nil])
      expect(cfg.fallback_to_full_suite?).to be(true)
      expect(cfg.targets).to eq(["Foo#a", "Bar#b"])
      expect(cfg.color?(io: nil)).to be(false)
      expect(described_class.new(color: true).color?(io: nil)).to be(true)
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

      cfg = described_class.load(config_file: yaml_path, include_killed: false, target_files: ["lib"])
      expect(cfg.format).to eq(:text)
      expect(cfg.profile).to eq(:default)
      expect(cfg.include_killed?).to be(false)
      expect(cfg.verbose?).to be(false)
      expect(cfg.resolve_targets.target_files).to eq(["lib/sample.rb"])
    end
  end
end
