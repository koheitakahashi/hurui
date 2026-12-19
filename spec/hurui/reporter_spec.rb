# frozen_string_literal: true

require "spec_helper"
require "json"

RSpec.describe "Hurui Reporters" do
  let(:source) do
    <<~RUBY
      class TagBuilder
        def label(x)
          return "<script>alert(1)</script>" if x > 0
          "none"
        end
      end
    RUBY
  end

  let(:index) { Hurui::Source::Index.new(source) }
  let(:subjects) { Hurui::Source::SubjectExtractor.extract("lib/tag_builder.rb", source, source_index: index) }
  let(:mutations) { Hurui::Mutator.generate(subjects.first, source, source_index: index) }

  let(:results) do
    [
      Hurui::MutationResult.new(mutation: mutations[0], status: :killed, duration: 0.01, killing_test: "spec/tag_spec.rb[1:1]", examples_run: 1),
      Hurui::MutationResult.new(mutation: mutations[1], status: :survived, duration: 0.02, examples_run: 2),
      Hurui::MutationResult.new(mutation: mutations[2], status: :uncovered, duration: 0.0)
    ]
  end

  let(:report) do
    Hurui::RunReport.new(
      results: results,
      duration: 0.25,
      phases: { planning: 0.05, baseline: 0.05, execution: 0.15 },
      source_indices: { "lib/tag_builder.rb" => index },
      cached_count: 1
    )
  end

  describe Hurui::Reporter::Text do
    it "renders summary, findings, suggestions, and min_score failure message" do
      cfg = Hurui::Config.new(min_score: 0.8, reporting: { suggest_tests: true })
      strict_report = Hurui::RunReport.new(
        results: results,
        duration: 0.25,
        phases: { planning: 0.05, baseline: 0.05, execution: 0.15 },
        source_indices: { "lib/tag_builder.rb" => index },
        cached_count: 1,
        min_score: 0.8
      )
      out = described_class.new(config: cfg).render(strict_report)

      expect(out).to include("Hurui v#{Hurui::VERSION} — FAIL (score: 33.33%)")
      expect(out).to include("Total: 3 | Killed: 1 | Survived: 1 | Uncovered: 1")
      expect(out).to include("Cached: 1 mutations")
      expect(out).to include("[SURVIVED]")
      expect(out).to include("[UNCOVERED]")
      expect(out).to include("Suggestion:")
      expect(out).to include("Minimum score 80.00% not met")
      expect(out).not_to include("Killed (1):")

      colored = described_class.new(config: cfg).render(strict_report, color: true)
      expect(colored).to include("\e[")

      killed_cfg = Hurui::Config.new(reporting: { include_killed: true })
      killed_out = described_class.new(config: killed_cfg).render(report)
      expect(killed_out).to include("Killed (1):")
      expect(killed_out).to include("spec/tag_spec.rb[1:1]")

      unresolved_res = Hurui::MutationResult.new(mutation: mutations[2], status: :unresolved, error_message: "No matching spec")
      unres_rep = Hurui::RunReport.new(results: [results[0], unresolved_res], duration: 0.1)
      unres_out = described_class.new(config: Hurui::Config.new).render(unres_rep)
      expect(unres_out).to include("[UNRESOLVED]")
      expect(unres_out).to include("No matching spec")
    end

    it "renders a clear baseline failure report" do
      cfg = Hurui::Config.new
      failed = Hurui::RunReport.new(results: [], duration: 0.1, baseline_failed: true, baseline_error: "spec failed")
      out = described_class.new(config: cfg).render(failed)

      expect(out).to include("BASELINE FAILED")
      expect(out).to include("spec failed")
    end
  end

  describe Hurui::Reporter::Json do
    it "shares the canonical RunReport#to_h schema and includes killed mutations only when include_killed is true" do
      cfg = Hurui::Config.new(reporting: { format: :json, suggest_tests: true })
      parsed = JSON.parse(described_class.new(config: cfg).render(report))

      expect(parsed["version"]).to eq(Hurui::VERSION)
      expect(parsed["passed"]).to be(true)
      expect(parsed.dig("summary", "killed")).to eq(1)
      expect(parsed.dig("summary", "survived")).to eq(1)
      expect(parsed.dig("summary", "uncovered")).to eq(1)
      expect(parsed["phases"]).to include("planning", "baseline", "execution")
      expect(parsed["survived"].first["suggestion"]).not_to be_nil
      expect(parsed["survived"].first["diff"]).to eq(report.diff_for(mutations[1]))
      expect(parsed).not_to have_key("killed")

      to_h = report.to_h(include_killed: false, include_diff: true, include_suggestion: true)
      expect(parsed.keys).to eq(to_h.keys.map(&:to_s))

      killed_cfg = Hurui::Config.new(reporting: { format: :json, include_killed: true })
      killed_parsed = JSON.parse(described_class.new(config: killed_cfg).render(report))
      expect(killed_parsed["killed"].length).to eq(1)
      expect(killed_parsed["killed"].first["killing_test"]).to eq("spec/tag_spec.rb[1:1]")
    end
  end

  describe Hurui::Reporter::Html do
    it "renders a self-contained HTML report with properly escaped diff content" do
      cfg = Hurui::Config.new(reporting: { format: :html, suggest_tests: true })
      html = described_class.new(config: cfg).render(report)

      expect(html).to include("<!DOCTYPE html>")
      expect(html).to include("Hurui Mutation Report")
      expect(html).to include("33.33%")
      expect(html).not_to include("<script>alert(1)</script>")
      expect(html).to include("&lt;script&gt;alert(1)&lt;/script&gt;")
      expect(html).to include("data-filter=\"issues\"")
      expect(html).to include("1 killed mutation(s) omitted")
      expect(html).not_to include("data-status=\"killed\"")

      html_with_killed = described_class.new(config: Hurui::Config.new(reporting: { format: :html, include_killed: true })).render(report)
      expect(html_with_killed).to include("data-status=\"killed\"")
    end

    it "renders a dedicated baseline failure banner and counts unresolved mutations in actionable total" do
      cfg = Hurui::Config.new(reporting: { format: :html })
      failed = Hurui::RunReport.new(results: [], duration: 0.1, baseline_failed: true, baseline_error: "boom <spec>")
      html_fail = described_class.new(config: cfg).render(failed)
      expect(html_fail).to include("BASELINE FAILED")
      expect(html_fail).to include("boom &lt;spec&gt;")
      expect(html_fail).not_to include("100.00%")

      unresolved_res = Hurui::MutationResult.new(mutation: mutations[2], status: :unresolved, error_message: "no spec")
      rep_with_unres = Hurui::RunReport.new(results: [results[0], unresolved_res], duration: 0.1)
      html_unres = described_class.new(config: cfg).render(rep_with_unres)
      expect(html_unres).to include("Actionable (1)")
    end

    it "renders UTF-8 HTML templates cleanly even when Encoding.default_external is US-ASCII" do
      require "open3"
      require "rbconfig"

      script = <<~RUBY
        require "hurui"
        cfg = Hurui::Config.new(reporting: { format: :html })
        rep = Hurui::RunReport.new(results: [], duration: 0.1, baseline_failed: true, baseline_error: "failed — 日本語")
        out = Hurui::Reporter::Html.new(config: cfg).render(rep)
        puts out.encoding.name
      RUBY
      lib_dir = File.expand_path("../lib", __dir__)
      stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-EUS-ASCII", "-I#{lib_dir}", "-e", script)
      expect(status.exitstatus).to eq(0), stderr
      expect(stdout.strip).to eq("UTF-8")
    end
  end

  describe "Hurui.register_reporter and RunReport pass/fail semantics" do
    it "allows registering and fetching custom reporters, enforces validation, and protects builtins" do
      custom_klass = Class.new(Hurui::Reporter::Base) do
        def render(rep, color: false)
          _ = color
          "custom:#{rep.killed}/#{rep.total}"
        end
      end

      Hurui.register_reporter(:custom_test_fmt, custom_klass)
      begin
        cfg = Hurui::Config.new(reporting: { format: :custom_test_fmt })
        expect(Hurui::Reporter.fetch(:custom_test_fmt, config: cfg).render(report)).to eq("custom:1/3")
      ensure
        Hurui.unregister_reporter(:custom_test_fmt)
      end
      expect(Hurui.reporters).not_to include(:custom_test_fmt)

      expect { Hurui.register_reporter(:json, custom_klass) }
        .to raise_error(Hurui::ConfigurationError, /built-in reporter/)
      expect { Hurui.register_reporter(:bad_rep, Object.new) }
        .to raise_error(Hurui::ConfigurationError, /must be a Class implementing #render/)
      expect { Hurui.register_reporter(:base_rep, Hurui::Reporter::Base) }
        .to raise_error(Hurui::ConfigurationError, /must be a Class implementing #render/)
      no_color_klass = Class.new { def render(_rep) = "" }
      expect { Hurui.register_reporter(:no_color_rep, no_color_klass) }
        .to raise_error(Hurui::ConfigurationError, /must be a Class implementing #render/)

      min_rep = Hurui::RunReport.new(results: results, duration: 2, min_score: 0.8)
      expect(min_rep).to be_frozen
      expect(min_rep.mutations_per_second).to eq(1.5)
      expect(min_rep.passed?).to be(false)
      expect(min_rep.passed?(min_score: 0.3)).to be(true)
      expect(min_rep.to_h[:summary][:killed]).to eq(1)
      expect(results.first.to_h[:status]).to eq(:killed)
    end

    it "fails when all mutations are unresolved, any error occurred, or fail_fast triggered" do
      unres = Hurui::MutationResult.new(mutation: mutations[0], status: :unresolved)
      rep_unres = Hurui::RunReport.new(results: [unres], duration: 0.1)
      expect(rep_unres.score).to eq(0.0)
      expect(rep_unres.passed?).to be(false)

      err = Hurui::MutationResult.new(mutation: mutations[0], status: :error, error_message: "boom")
      rep_err = Hurui::RunReport.new(results: [results[0], err], duration: 0.1)
      expect(rep_err.passed?).to be(false)

      rep_ff = Hurui::RunReport.new(results: [results[0]], duration: 0.1, fail_fast_triggered: true)
      expect(rep_ff.passed?).to be(false)
    end

    it "counts timeouts as detected (killed-equivalent) in score and emits warning rather than error in GitHub format" do
      to_res = Hurui::MutationResult.new(mutation: mutations[0], status: :timeout, duration: 1.0, error_message: "Timed out")
      rep_all_to = Hurui::RunReport.new(results: [to_res], duration: 1.0)
      expect(rep_all_to.denominator).to eq(1)
      expect(rep_all_to.score).to eq(1.0)
      expect(rep_all_to.passed?).to be(true)

      rep_mixed = Hurui::RunReport.new(results: [to_res, results[1]], duration: 1.0)
      expect(rep_mixed.denominator).to eq(2)
      expect(rep_mixed.score).to eq(0.5)

      gh_out = Hurui::Reporter::Github.new(config: Hurui::Config.new(reporting: { format: :github })).render(rep_all_to)
      expect(gh_out).to include("::warning file=lib/tag_builder.rb")
      expect(gh_out).not_to include("::error file=lib/tag_builder.rb")

      html_out = Hurui::Reporter::Html.new(config: Hurui::Config.new(reporting: { format: :html })).render(rep_all_to)
      expect(html_out).to include("Actionable (0)")
    end
  end

  describe Hurui::Reporter::Github do
    it "renders GitHub Actions workflow annotations with escaped properties and summary" do
      cfg = Hurui::Config.new(min_score: 0.8, reporting: { format: :github, suggest_tests: true })
      strict_report = Hurui::RunReport.new(
        results: results,
        duration: 0.25,
        phases: { planning: 0.05, baseline: 0.05, execution: 0.15 },
        source_indices: { "lib/tag_builder.rb" => index },
        min_score: 0.8
      )
      out = described_class.new(config: cfg).render(strict_report)

      expect(out).to include("::warning file=lib/tag_builder.rb,line=")
      expect(out).to include("title=[SURVIVED]")
      expect(out).to include("title=[UNCOVERED]")
      expect(out).to include("%0A")
      expect(out).to include("::error title=Hurui Minimum Score Not Met::")
    end

    it "renders an error annotation when baseline fails" do
      cfg = Hurui::Config.new(reporting: { format: :github })
      failed = Hurui::RunReport.new(results: [], duration: 0.1, baseline_failed: true, baseline_error: "line1\nline2")
      out = described_class.new(config: cfg).render(failed)

      expect(out).to eq("::error title=Hurui Baseline Failed::line1%0Aline2\n")
    end

    it "reports execution errors and unresolved specs with distinct titles rather than Minimum Score Not Met" do
      cfg = Hurui::Config.new(min_score: 0.0, reporting: { format: :github })
      err_res = Hurui::MutationResult.new(mutation: mutations[0], status: :error, error_message: "crash")
      rep_err = Hurui::RunReport.new(results: [results[0], err_res], duration: 0.1)
      out_err = described_class.new(config: cfg).render(rep_err)
      expect(out_err).to include("::error title=Hurui Execution Errors::")
      expect(out_err).not_to include("Minimum Score Not Met")

      unres = Hurui::MutationResult.new(mutation: mutations[0], status: :unresolved)
      rep_unres = Hurui::RunReport.new(results: [unres], duration: 0.1)
      out_unres = described_class.new(config: cfg).render(rep_unres)
      expect(out_unres).to include("::error title=Hurui Unresolved Specs::")
    end
  end
end
