# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "stringio"
require "tmpdir"

RSpec.describe "Phase 3 Decoupling & Extensibility" do
  describe "Runner progress listeners and custom isolation DI" do
    it "invokes on_progress and listener hooks without coupling Runner to TTY rendering" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "lib"))
        FileUtils.mkdir_p(File.join(dir, "spec"))
        File.write(File.join(dir, "lib/sample.rb"), "class Sample\n  def add(val)\n    val + 1\n  end\nend\n")
        File.write(File.join(dir, "spec/sample_spec.rb"), "RSpec.describe 'Sample' {}\n")

        events = []
        listener = Object.new
        listener.define_singleton_method(:on_mutation_result) { |_res, done:, total:| events << [:tick, done, total] }
        listener.define_singleton_method(:on_execution_finish) { events << [:finish] }

        progress_ticks = []
        isolation_calls = []
        fake_isolation = Object.new
        fake_isolation.define_singleton_method(:prepare_workers) do |**|
          isolation_calls << :prepare
          nil
        end
        fake_isolation.define_singleton_method(:before_fork) do |**|
          isolation_calls << :before_fork
          nil
        end
        fake_isolation.define_singleton_method(:after_fork) { |**| nil }
        fake_isolation.define_singleton_method(:cleanup) do |_plan, **|
          isolation_calls << :cleanup
          nil
        end
        fake_isolation.define_singleton_method(:transient_error?) { |_exc| false }

        fake_integration = Class.new(Hurui::Integration::Base) do
          attr_reader :prepared_config

          def prepare(config:, **)
            @prepared_config = config
            super
          end

          def load_specs(_spec_files) = 1
          def run_baseline_isolated(target_files:) = !target_files.nil? # rubocop:disable Naming/PredicateMethod
          def run_mutation(_mutation, spec_files:, **) = Hurui::Integration::MutationOutcome.new(status: :killed, killing_test: spec_files.first, examples_run: 1)
        end.new

        cfg = Hurui::Config.new(root: dir, target_files: ["lib/sample.rb"], spec_files: ["spec/sample_spec.rb"], jobs: 1)
        report = Hurui.run(
          cfg,
          integration: fake_integration,
          listener: listener,
          on_progress: ->(done:, total:, result:) { progress_ticks << [done, total, result.status] },
          isolation: fake_isolation
        )

        expect(fake_integration.prepared_config).to eq(cfg)
        expect(report.killed).to eq(report.total)
        expect(progress_ticks.length).to eq(report.total)
        expect(events.last).to eq([:finish])
        expect(isolation_calls).to include(:prepare, :before_fork, :cleanup)
      end
    end

    it "resolves integration: passed by Symbol name to Hurui.run and survives listener exceptions" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "lib"))
        FileUtils.mkdir_p(File.join(dir, "spec"))
        File.write(File.join(dir, "lib/sample.rb"), "class Sample\n  def add(val)\n    val + 1\n  end\nend\n")
        File.write(File.join(dir, "spec/sample_spec.rb"), "RSpec.describe 'Sample' {}\n")

        custom_klass = Class.new(Hurui::Integration::Base) do
          def load_specs(_spec_files) = 1
          def run_baseline_isolated(target_files:) = !target_files.nil? # rubocop:disable Naming/PredicateMethod
          def run_mutation(_mutation, spec_files:, **) = Hurui::Integration::MutationOutcome.new(status: :killed, killing_test: spec_files.first, examples_run: 1)
        end

        finished = false
        flaky_listener = Object.new
        flaky_listener.define_singleton_method(:on_mutation_result) { |_res, **| raise "listener boom" }
        flaky_listener.define_singleton_method(:on_execution_finish) { finished = true }

        Hurui.register_integration(:by_name_test, custom_klass)
        begin
          report = Hurui.run(
            "lib/sample.rb",
            root: dir,
            spec_files: ["spec/sample_spec.rb"],
            jobs: 1,
            integration: :by_name_test,
            listener: flaky_listener
          )
          expect(report.killed).to eq(report.total)
          expect(finished).to be(true)
        ensure
          Hurui.unregister_integration(:by_name_test)
        end
      end
    end

    it "propagates isolation: DI to Integration::Rspec via Integration::Registry and falls back when isolation is nil" do
      custom_isolation = Object.new
      cfg = Hurui::Config.new
      runner = Hurui::Integration::Registry.fetch(:rspec, config: cfg, isolation: custom_isolation)
      expect(runner.instance_variable_get(:@isolation)).to equal(custom_isolation)

      fallback_runner = Hurui::Integration::Rspec.new(cfg, isolation: nil)
      expect(fallback_runner.instance_variable_get(:@isolation)).to eq(Hurui::Worker::DbIsolation)

      new_cfg = cfg.with(debug: true)
      fallback_runner.prepare(config: new_cfg, isolation: custom_isolation)
      expect(fallback_runner.instance_variable_get(:@config)).to eq(new_cfg)
      expect(fallback_runner.instance_variable_get(:@isolation)).to equal(custom_isolation)
    end

    it "does not print a trailing newline from CLI::ProgressBar when nothing was rendered and renders ticks cleanly" do
      io = StringIO.new
      bar = Hurui::CLI::ProgressBar.new(io: io)
      bar.on_execution_finish
      expect(io.string).to eq("")

      bar.on_mutation_result(nil, done: 1, total: 12)
      expect(io.string).to eq("")

      bar.on_mutation_result(nil, done: 10, total: 12)
      expect(io.string).to include("[hurui] 10/12 (83.3%)")

      bar.on_mutation_result(nil, done: 12, total: 12)
      expect(io.string).to include("[hurui] 12/12 (100.0%)")

      bar.on_execution_finish
      expect(io.string).to end_with("\n")
    end
  end

  describe Hurui::Integration::Registry do
    it "registers and fetches custom integrations while protecting built-in :rspec" do
      custom_klass = Class.new(Hurui::Integration::Base) do
        def load_specs(_spec_files) = 0
        def run_baseline_isolated(target_files:) = !target_files.nil? # rubocop:disable Naming/PredicateMethod
        def run_mutation(_mutation, spec_files:, **) = Hurui::Integration::MutationOutcome.new(status: :killed, killing_test: spec_files.first, examples_run: 1)
      end

      rspec_subclass = Class.new(Hurui::Integration::Rspec)

      Hurui.register_integration(:fake_test_framework, custom_klass)
      Hurui.register_integration(:custom_rspec_sub, rspec_subclass)
      begin
        expect(Hurui.integrations).to include(:rspec, :fake_test_framework, :custom_rspec_sub)
        cfg = Hurui::Config.new(integration: :fake_test_framework)
        instance = described_class.fetch(:fake_test_framework, config: cfg)
        expect(instance).to be_a(custom_klass)

        sub_instance = described_class.fetch(:custom_rspec_sub, config: cfg)
        expect(sub_instance).to be_a(rspec_subclass)
      ensure
        Hurui.unregister_integration(:fake_test_framework)
        Hurui.unregister_integration(:custom_rspec_sub)
      end

      expect { Hurui.register_integration(:rspec, custom_klass) }
        .to raise_error(Hurui::ConfigurationError, /built-in integration/)
      expect { Hurui.register_integration(:bad_int, Object.new) }
        .to raise_error(Hurui::ConfigurationError, /must be a Class/)
      non_base = Class.new { def run_mutation(*); end }
      expect { Hurui.register_integration(:non_base_int, non_base) }
        .to raise_error(Hurui::ConfigurationError, /inheriting from Hurui::Integration::Base/)
    end
  end

  describe "Custom operator metadata and Mutator policy" do
    it "registers description, light profile flag, and suggestion_hint (including literal %) for custom operators" do
      Hurui.register_operator(
        :custom_heavy_op,
        description: "Replaces body with 999",
        light: false,
        suggestion_hint: "Ensure 100% branch coverage at %<location>s."
      ) do |def_node, ctx|
        ctx.emit_node(def_node.body, "999", whole_body: true) if def_node.body
      end

      begin
        spec = Hurui::Mutator::Operators.spec_for(:custom_heavy_op)
        expect(spec.description).to eq("Replaces body with 999")
        expect(spec.light).to be(false)

        src = "class Demo\n  def val\n    42\n  end\nend\n"
        idx = Hurui::Source::Index.new(src)
        subj = Hurui::Source::SubjectExtractor.extract("lib/demo.rb", src, source_index: idx).first

        light_policy = Hurui::Config.new(mutation: { profile: :light }).mutation
        light_muts = Hurui::Mutator.generate(subj, src, source_index: idx, policy: light_policy)
        expect(light_muts.map(&:operator)).not_to include(:custom_heavy_op)

        default_policy = Hurui::Config.new(mutation: { profile: :default }).mutation
        default_muts = Hurui::Mutator.generate(subj, src, source_index: idx, policy: default_policy)
        heavy_mut = default_muts.find { |mut| mut.operator == :custom_heavy_op }
        expect(heavy_mut).not_to be_nil
        expect(Hurui::Mutator::Suggestion.for(heavy_mut)).to include("Ensure 100% branch coverage at lib/demo.rb:")
      ensure
        Hurui.unregister_operator(:custom_heavy_op)
      end
    end
  end

  describe "Probe-first status propagation and polymorphic Integration lifecycle" do
    it "preserves :uncovered probe status on implied mutations without triggering fail_fast" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "lib"))
        FileUtils.mkdir_p(File.join(dir, "spec"))
        File.write(File.join(dir, "lib/sample.rb"), "class Sample\n  def add(val)\n    val + 1\n  end\nend\n")
        File.write(File.join(dir, "spec/sample_spec.rb"), "RSpec.describe 'Sample' {}\n")

        cleanup_called = false
        uncovered_integration = Class.new(Hurui::Integration::Base) do
          define_method(:load_specs) { |_spec_files| 1 }
          define_method(:run_baseline_isolated) { |target_files:| !target_files.nil? }
          define_method(:run_mutation) do |_mutation, **|
            Hurui::Integration::MutationOutcome.new(status: :uncovered, duration: 0.001)
          end
          define_method(:cleanup!) { cleanup_called = true }
        end.new

        report = Hurui.run(
          "lib/sample.rb",
          root: dir,
          spec_files: ["spec/sample_spec.rb"],
          jobs: 1,
          fail_fast: 1,
          mutation: { probe_first: true, skip_uncovered: true },
          integration: uncovered_integration
        )

        expect(cleanup_called).to be(true)
        expect(report.fail_fast_triggered?).to be(false)
        expect(report.survived).to eq(0)
        expect(report.uncovered).to eq(report.total)
        implied_entries = report.uncovered_results.reject { |res| res.implied_by.nil? }
        expect(implied_entries).not_to be_empty
      end
    end

    it "supports polymorphic Integration::Rspec.new and legacy custom #prepare signatures without isolation:" do
      custom_isolation = Object.new
      cfg = Hurui::Config.new

      bare_rspec = Hurui::Integration::Rspec.new
      Hurui::Integration::Registry.prepare_instance(bare_rspec, config: cfg, isolation: custom_isolation)
      expect(bare_rspec.instance_variable_get(:@config)).to eq(cfg)
      expect(bare_rspec.instance_variable_get(:@isolation)).to equal(custom_isolation)

      legacy_integration_klass = Class.new(Hurui::Integration::Base) do
        attr_reader :received_config

        def prepare(config:, subject_line_ranges: {}, logger: nil)
          @received_config = config
          @subject_line_ranges = subject_line_ranges
          @logger = logger
          self
        end
      end

      Hurui.register_integration(:legacy_sig_test, legacy_integration_klass)
      begin
        fetched = Hurui::Integration::Registry.fetch(:legacy_sig_test, config: cfg, isolation: custom_isolation)
        expect(fetched.received_config).to eq(cfg)
      ensure
        Hurui.unregister_integration(:legacy_sig_test)
      end
    end
  end
end
