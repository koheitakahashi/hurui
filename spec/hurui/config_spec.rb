# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

RSpec.describe Hurui::Config do
  it "keeps Config.new pure (no implicit .hurui.yml, plugin require, or Git/FS I/O) and resolves targets via #resolve_targets" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, ".hurui.yml"), "mutation:\n  profile: light\n")
      unloaded_plugin = File.join(dir, "never_required.rb")
      marker_file = File.join(dir, "side_effect.txt")
      File.write(unloaded_plugin, "File.write(#{marker_file.inspect}, 'loaded')\n")

      Dir.chdir(dir) do
        cfg = described_class.new(
          require: [unloaded_plugin],
          target_files: ["lib/foo.rb:10", "lib/bar.rb:5-12", "lib/baz.rb:20-"],
          since: nil
        )
        expect(File.exist?(marker_file)).to be(false)
        expect(cfg.mutation.profile).to eq(:default)
        expect(cfg.target_files).to eq(["lib/foo.rb:10", "lib/bar.rb:5-12", "lib/baz.rb:20-"])
        expect(cfg.target_files).to be_frozen
        expect(cfg.exclude).to be_frozen
        expect(cfg.specs.mappings).to be_frozen

        resolved = cfg.resolve_targets
        expect(resolved.target_files).to eq(%w[lib/foo.rb lib/bar.rb lib/baz.rb])
        expect(resolved.line_ranges["lib/foo.rb"]).to eq([10..10])
        expect(resolved.line_ranges["lib/bar.rb"]).to eq([5..12])
        expect(resolved.line_ranges["lib/baz.rb"]).to eq([20..Float::INFINITY])
      end
    end
  end

  it "supports #with deep-merging, #to_h round-trip symmetry, and value equality" do
    base = described_class.new(
      min_score: 0.5,
      targets: ["Foo#bar"],
      mutation: { profile: :default, skip_sites: [:logging] },
      reporting: { format: ["text", "html:tmp/report.html"] }
    )
    expect(described_class.new(**base.to_h)).to eq(base)

    derived = base.with(min_score: 0.85, mutation: { profile: :light }, reporting: { format: :json })
    expect(base.mutation.profile).to eq(:default)
    expect(base.min_score).to eq(0.5)
    expect(derived.mutation.profile).to eq(:light)
    expect(derived.mutation.skip_sites).to eq([:logging])
    expect(derived.min_score).to eq(0.85)
    expect(derived.targets).to eq(["Foo#bar"])
    expect(derived.reporting.format).to eq(:json)
    expect(derived.output_targets.length).to eq(1)
    expect(derived.to_h[:min_score]).to eq(0.85)

    expect { described_class.new(reporting: { format: ["json:a.json"] }, output: "b.json") }
      .to raise_error(Hurui::ConfigurationError, /Cannot combine --output/)
    expect { described_class.new(reporting: { format: %w[text json] }, output: "out.txt") }
      .to raise_error(Hurui::ConfigurationError, /Cannot combine --output/)
  end

  it "loads structured .hurui.yml via Config.load (including YAML anchors and include:) and supports skip_config_file" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      File.write(File.join(dir, "lib/sample.rb"), "class Sample; end\n")
      File.write(File.join(dir, ".hurui.yml"), <<~YAML)
        include:
          - lib
        min_score: 0.85
        baseline: true
        mutation:
          profile: light
          skip_sites:
            - logging
            - heredocs
        specs:
          preload: spec/custom_helper.rb
          mappings:
            ./app/models/order.rb: &order_specs
              - ./spec/requests/orders_spec.rb
            ./app/models/order_item.rb: *order_specs
      YAML

      Dir.chdir(dir) do
        cfg = described_class.load(specs: { preload: false }, baseline: false)
        expect(cfg.mutation.light?).to be(true)
        expect(cfg.min_score).to eq(0.85)
        expect(cfg.effective_preload).to be_nil
        expect(cfg.baseline?).to be(false)
        expect(cfg.mutation.skip_sites).to eq(%i[logging heredocs])
        expect(cfg.resolve_targets.target_files).to eq(["lib/sample.rb"])
        expect(cfg.specs.mappings).to eq(
          "app/models/order.rb" => ["spec/requests/orders_spec.rb"],
          "app/models/order_item.rb" => ["spec/requests/orders_spec.rb"]
        )

        skipped = described_class.load(skip_config_file: true)
        expect(skipped.mutation.profile).to eq(:default)
        expect(skipped.min_score).to eq(0.0)
      end
    end
  end

  it "raises ConfigurationError on invalid formats, profiles, malformed YAML, or removed legacy keys" do
    expect { described_class.new(reporting: { format: :xml }) }.to raise_error(Hurui::ConfigurationError, /Invalid format/)
    expect { described_class.new(mutation: { profile: :ultra }) }.to raise_error(Hurui::ConfigurationError, /Invalid profile/)
    expect { described_class.new(verbose: true) }.to raise_error(Hurui::ConfigurationError, /Unknown configuration key/)
    expect { described_class.new(skip_config_file: true) }.to raise_error(Hurui::ConfigurationError, /Unknown configuration key/)
    expect { described_class.new(stop_on_kill: false) }.to raise_error(Hurui::ConfigurationError, /Unknown configuration key/)
    expect { described_class.new(mutation: { unknown_nested: 1 }) }.to raise_error(Hurui::ConfigurationError, /Unknown configuration key/)

    Dir.mktmpdir do |dir|
      File.write(File.join(dir, ".hurui.yml"), "mutation: [unterminated")
      Dir.chdir(dir) do
        expect { described_class.load }.to raise_error(Hurui::ConfigurationError, /Invalid YAML/)
      end
    end
  end

  it "strictly validates option types and rejects nil for non-nullable keys" do
    expect { described_class.new(min_score: "abc") }.to raise_error(Hurui::ConfigurationError, /Invalid min_score/)
    expect { described_class.new(min_score: nil) }.to raise_error(Hurui::ConfigurationError, /Invalid min_score/)
    expect { described_class.new(min_score: Float::NAN) }.to raise_error(Hurui::ConfigurationError, /Invalid min_score/)
    expect { described_class.new(min_score: Float::INFINITY) }.to raise_error(Hurui::ConfigurationError, /Invalid min_score/)
    expect { described_class.new(timeout: { seconds: Float::INFINITY }) }.to raise_error(Hurui::ConfigurationError, /Invalid timeout.seconds/)
    expect { described_class.new(jobs: "2foo") }.to raise_error(Hurui::ConfigurationError, /Invalid jobs/)
    expect { described_class.new(fail_fast: true) }.to raise_error(Hurui::ConfigurationError, /Invalid fail_fast/)
    expect { described_class.new(reporting: { format: 123 }) }.to raise_error(Hurui::ConfigurationError, /Invalid reporting.format/)
    expect { described_class.new(mutation: { profile: 123 }) }.to raise_error(Hurui::ConfigurationError, /Invalid mutation.profile/)
    expect { described_class.new(reporting: { color: "invalid" }) }.to raise_error(Hurui::ConfigurationError, /Invalid color/)
    expect { described_class.new(specs: { mappings: ["not_a_hash"] }) }.to raise_error(Hurui::ConfigurationError, /Invalid specs.mappings/)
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
    subjects = Hurui::Source::SubjectExtractor.extract("app/services/billing/invoice.rb", source)
    inst = subjects.find { |subj| subj.method_name == "total" }
    sing = subjects.find { |subj| subj.method_name == "build" }

    expect(described_class.new(targets: ["Billing::Invoice#total"]).subject_matches_target?(inst)).to be(true)
    expect(described_class.new(targets: ["Billing::Invoice#total"]).subject_matches_target?(sing)).to be(false)
    expect(described_class.new(targets: ["Billing::Invoice#"]).subject_matches_target?(inst)).to be(true)
    expect(described_class.new(targets: ["Billing::Invoice#"]).subject_matches_target?(sing)).to be(false)
    expect(described_class.new(targets: ["Billing::Invoice."]).subject_matches_target?(sing)).to be(true)
    expect(described_class.new(targets: ["Billing::Invoice."]).subject_matches_target?(inst)).to be(false)
    expect(described_class.new(targets: ["Billing*"]).subject_matches_target?(inst)).to be(true)
    expect(described_class.new(targets: ["source:app/services/**/*.rb"]).subject_matches_target?(inst)).to be(true)
    expect(described_class.new(targets: ["source:app/models/**/*.rb"]).subject_matches_target?(inst)).to be(false)
  end

  it "computes fixed and adaptive timeouts with contention clamping" do
    fixed = described_class.new(timeout: { seconds: 12.5 })
    expect(fixed.effective_timeout(0.5, worker_count: 4)).to eq(12.5)

    adaptive = described_class.new(timeout: { factor: 10.0 })
    expect(adaptive.effective_timeout(0.1, worker_count: 1)).to eq(Hurui::Config::Timeout::DEFAULT_FLOOR)
    expect(adaptive.effective_timeout(2.0, worker_count: 1)).to eq(20.0)
    expect(adaptive.effective_timeout(20.0, worker_count: 4)).to eq(Hurui::Config::Timeout::DEFAULT_CEILING)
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
      File.write(custom, "min_score: 0.9\nmutation:\n  profile: light\nreporting:\n  format: github\n")

      cfg = described_class.load(custom)
      expect(cfg.mutation.light?).to be(true)
      expect(cfg.reporting.github?).to be(true)
      expect(cfg.min_score).to eq(0.9)

      expect do
        described_class.load(File.join(dir, "missing.yml"))
      end.to raise_error(Hurui::ConfigurationError, /Config file not found/)
    end
  end

  it "validates unknown keys, skip_sites, operators, numeric bounds, and non-Hash YAML" do
    expect { described_class.new(unknown_option: 1) }
      .to raise_error(Hurui::ConfigurationError, /Unknown configuration key/)
    expect { described_class.new(mutation: { skip_sites: ["typo_site"] }) }
      .to raise_error(Hurui::ConfigurationError, /Invalid skip_sites/)
    expect { described_class.new(mutation: { disable_operators: [:not_an_op] }) }
      .to raise_error(Hurui::ConfigurationError, /Unknown mutation operator/)
    expect { described_class.new(min_score: 85) }
      .to raise_error(Hurui::ConfigurationError, /between 0.0 and 1.0/)
    expect { described_class.new(fail_fast: 0) }
      .to raise_error(Hurui::ConfigurationError, /fail_fast/)
    expect { described_class.new(jobs: 0) }
      .to raise_error(Hurui::ConfigurationError, /jobs/)
    expect { described_class.new(timeout: { seconds: -1 }) }
      .to raise_error(Hurui::ConfigurationError, /timeout.seconds/)
    expect { described_class.new(timeout: { factor: 0 }) }
      .to raise_error(Hurui::ConfigurationError, /timeout.factor/)

    Dir.mktmpdir do |dir|
      bad_yaml = File.join(dir, "bad.yml")
      File.write(bad_yaml, "- item1\n- item2\n")
      expect { described_class.load(bad_yaml) }
        .to raise_error(Hurui::ConfigurationError, /expected a YAML mapping/)
    end
  end

  it "supports additive exclude/skip_sites/disable_operators, specs.fallback_full_suite, repeatable targets, root, and color?" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      File.write(File.join(dir, "lib/a.rb"), "class A; end\n")
      File.write(File.join(dir, "lib/b.rb"), "class B; end\n")
      File.write(File.join(dir, ".hurui.yml"), <<~YAML)
        exclude:
          - lib/a.rb
        mutation:
          skip_sites:
            - logging
          disable_operators:
            - symbol_literal
        specs:
          fallback_full_suite: true
      YAML

      cfg = described_class.load(
        root: dir,
        target_files: ["lib"],
        exclude: ["lib/b.rb"],
        mutation: { skip_sites: [:requires], disable_operators: [:call_to_nil] },
        targets: ["Foo#a", "Bar#b"]
      )

      expect(cfg.resolve_targets.target_files).to eq([])
      expect(cfg.exclude).to eq(["lib/a.rb", "lib/b.rb"])
      expect(cfg.mutation.skip_sites).to eq(%i[logging requires])
      expect(cfg.mutation.disable_operators).to eq(%i[symbol_literal call_to_nil])
      expect(cfg.specs.fallback_full_suite?).to be(true)
      expect(cfg.targets).to eq(["Foo#a", "Bar#b"])
      expect(cfg.reporting.color?(io: nil)).to be(false)
      expect(described_class.new(reporting: { color: true }).reporting.color?(io: nil)).to be(true)

      fake_tty = Object.new
      fake_tty.define_singleton_method(:tty?) { true }
      prev_no_color = ENV.fetch("NO_COLOR", nil)
      begin
        ENV.delete("NO_COLOR")
        expect(described_class.new.reporting.color?(io: fake_tty)).to be(true)

        ENV["NO_COLOR"] = ""
        expect(described_class.new.reporting.color?(io: fake_tty)).to be(true)

        ENV["NO_COLOR"] = "1"
        expect(described_class.new.reporting.color?(io: fake_tty)).to be(false)
        expect(described_class.new(reporting: { color: true }).reporting.color?(io: fake_tty)).to be(true)
        expect(described_class.new(reporting: { color: false }).reporting.color?(io: fake_tty)).to be(false)
      ensure
        prev_no_color.nil? ? ENV.delete("NO_COLOR") : ENV["NO_COLOR"] = prev_no_color
      end
    end
  end

  it "honors YAML root: and lets CLI overrides replace reporting.include_killed" do
    Dir.mktmpdir do |dir|
      sub = File.join(dir, "project")
      FileUtils.mkdir_p(File.join(sub, "lib"))
      File.write(File.join(sub, "lib/sample.rb"), "class Sample; end\n")
      yaml_path = File.join(dir, "hurui.yml")
      File.write(yaml_path, <<~YAML)
        root: #{sub}
        reporting:
          include_killed: true
      YAML

      cfg = described_class.load(yaml_path, reporting: { include_killed: false }, target_files: ["lib"])
      expect(cfg.reporting.format).to eq(:text)
      expect(cfg.mutation.profile).to eq(:default)
      expect(cfg.reporting.include_killed?).to be(false)
      expect(cfg.resolve_targets.target_files).to eq(["lib/sample.rb"])
    end
  end

  it "handles line_ranges with single Range, #with(output:), non-String YAML keys, and strict section types" do
    cfg_lr = described_class.new(line_ranges: { "lib/a.rb" => 1..5 })
    expect(cfg_lr.line_ranges["lib/a.rb"]).to eq([1..5])
    expect { described_class.new(line_ranges: { "lib/a.rb" => [1, 2] }) }
      .to raise_error(Hurui::ConfigurationError, /Invalid line_ranges/)

    cfg_out = described_class.new(output: "a.txt").with(output: "b.txt")
    expect(cfg_out.output_targets.first.output).to eq("b.txt")
    cfg_out_color = described_class.new(output: "a.txt").with(output: "b.txt", reporting: { color: false })
    expect(cfg_out_color.output_targets.first.output).to eq("b.txt")
    expect(cfg_out_color.reporting.color).to be(false)
    expect { cfg_out.with(mutation: { 123 => :light }) }.to raise_error(Hurui::ConfigurationError, /Invalid configuration key/)
    expect { described_class.new(output: "") }.to raise_error(Hurui::ConfigurationError, /Invalid output/)
    expect(cfg_out.to_h[:reporting][:format]).to eq("text:b.txt")

    report = Hurui::RunReport.new(results: [], duration: 2, phases: { planning: 1 })
    expect(report.phases[:planning]).to be_a(Float)
    expect(report.phases[:planning]).to eq(1.0)

    Dir.mktmpdir do |dir|
      marker_path = File.join(dir, "loaded.txt")
      plugin_path = File.join(dir, "runner_loaded_plugin.rb")
      File.write(plugin_path, "File.write(#{marker_path.inspect}, 'loaded')\n")

      expect { Hurui.run("lib/a.rb", root: dir, require: [plugin_path], unknown_opt: 1) }
        .to raise_error(Hurui::ConfigurationError, /Unknown configuration key/)
      expect(File.exist?(marker_path)).to be(false)

      prebuilt = described_class.new(root: dir, require: [plugin_path])
      Hurui::Runner.new(config: prebuilt)
      expect(File.exist?(marker_path)).to be(true)
    end

    expect { described_class.new(mutation: cfg_out.cache) }.to raise_error(Hurui::ConfigurationError, /Invalid mutation section/)
    expect { described_class.new(specs: { preload: true }) }.to raise_error(Hurui::ConfigurationError, /Invalid specs.preload/)
    expect { described_class.new(database: { pg_maintenance_db: "" }) }.to raise_error(Hurui::ConfigurationError, /pg_maintenance_db/)

    Dir.mktmpdir do |dir|
      bad_keys = File.join(dir, "num_key.yml")
      File.write(bad_keys, "123: foo\n")
      expect { described_class.load(bad_keys) }.to raise_error(Hurui::ConfigurationError, /Invalid configuration key/)

      bad_section = File.join(dir, "bad_sec.yml")
      File.write(bad_section, "mutation: light\n")
      expect { described_class.load(bad_section, mutation: { profile: :default }) }
        .to raise_error(Hurui::ConfigurationError, /Invalid mutation section/)

      yaml_output = File.join(dir, "out_key.yml")
      File.write(yaml_output, "output: report.txt\n")
      expect { described_class.load(yaml_output) }.to raise_error(Hurui::ConfigurationError, /Unknown configuration key/)
    end
  end

  it "uses capped Platform.default_jobs when jobs is nil, while honoring explicit jobs above the cap" do
    allow(Hurui::Support::Platform).to receive(:default_jobs).and_return(Hurui::Support::Platform::DEFAULT_MAX_AUTO_JOBS)

    auto_cfg = described_class.new
    expect(auto_cfg.effective_jobs).to eq(Hurui::Support::Platform::DEFAULT_MAX_AUTO_JOBS)

    explicit_cfg = described_class.new(jobs: 16)
    expect(explicit_cfg.effective_jobs).to eq(16)
  end

  it "validates root before ConfigLoader, supports timeout.baseline_seconds, and unifies #to_config_hash across sections" do
    expect(Hurui::ConfigLoader).not_to receive(:load)
    expect { described_class.load(root: 123) }.to raise_error(Hurui::ConfigurationError, /Invalid root/)

    cfg = described_class.new(timeout: { seconds: 45.0, baseline_seconds: 600.0 })
    expect(cfg.effective_baseline_timeout).to eq(600.0)
    expect(described_class.new(timeout: { seconds: 45.0 }).effective_baseline_timeout).to eq(450.0)
    expect(described_class.new.effective_baseline_timeout).to eq(300.0)
    expect { described_class.new(timeout: { baseline_seconds: 0 }) }
      .to raise_error(Hurui::ConfigurationError, /timeout\.baseline_seconds/)

    %i[mutation specs reporting timeout database cache].each do |section|
      expect(cfg.public_send(section)).to respond_to(:to_config_hash)
    end
    expect(described_class.new(**cfg.to_h)).to eq(cfg)
  end
end
