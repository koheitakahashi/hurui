# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "open3"

RSpec.describe "Hurui CLI & End-to-End Execution" do
  let(:exe) { File.expand_path("../../exe/hurui", __dir__) }

  def run_hurui(*args, chdir:)
    Open3.capture3(RbConfig.ruby, exe, *args, chdir: chdir)
  end

  def create_sample_project(dir)
    FileUtils.mkdir_p(File.join(dir, "lib"))
    FileUtils.mkdir_p(File.join(dir, "spec"))
    File.write(File.join(dir, "spec/spec_helper.rb"), <<~RUBY)
      $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
    RUBY

    File.write(File.join(dir, "lib/pricing.rb"), <<~RUBY)
      # frozen_string_literal: true

      class Pricing
        def discount(total, vip: false)
          return 0 if total <= 0

          rate = vip ? 20 : 10
          (total * rate) / 100
        end

        def untouched_method(x)
          x + 42
        end
      end
    RUBY

    File.write(File.join(dir, "spec/pricing_spec.rb"), <<~RUBY)
      # frozen_string_literal: true

      require_relative "spec_helper"
      require "pricing"

      RSpec.describe Pricing do
        subject(:pricing) { described_class.new }

        it "returns 0 for negative totals" do
          expect(pricing.discount(-5)).to eq(0)
        end

        it "computes regular 10% discount" do
          expect(pricing.discount(200)).to eq(20)
        end

        it "computes vip 20% discount" do
          expect(pricing.discount(200, vip: true)).to eq(40)
        end
      end
    RUBY
  end

  it "runs end-to-end mutation testing and emits text, json, and html reports with suggestions" do
    Dir.mktmpdir do |dir|
      create_sample_project(dir)

      out, err, status = run_hurui("run", "lib/pricing.rb", "--format", "json", "--suggest-tests", "--no-progress", chdir: dir)
      expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"

      data = JSON.parse(out)
      expect(data["summary"]["killed"]).to be > 10
      expect(data["summary"]["survived"]).to be >= 1
      expect(data["summary"]["uncovered"]).to be >= 1
      expect(data["survived"].first["suggestion"]).to include("it \"covers")

      out_txt, _err, st_fail = run_hurui("run", "lib/pricing.rb", "--min-score", "0.99", "--no-progress", chdir: dir)
      expect(st_fail.exitstatus).to eq(1)
      expect(out_txt).to include("FAIL")
      expect(out_txt).to include("Minimum score 99.00% not met")

      html_path = File.join(dir, "report.html")
      _out_h, err_h, st_h = run_hurui("run", "lib/pricing.rb", "--format", "html", "--output", html_path, "--no-progress", chdir: dir)
      expect(st_h.exitstatus).to eq(0), "stderr: #{err_h}"
      html = File.read(html_path)
      expect(html).to include("<!DOCTYPE html>")
      expect(html).to include("Hurui Mutation Report")
      expect(html).to include("Pricing#discount")
    end
  end

  it "supports --incremental caching, --probe-first, subjects, and init" do
    Dir.mktmpdir do |dir|
      create_sample_project(dir)

      out_init, _, st_init = run_hurui("init", chdir: dir)
      expect(st_init.exitstatus).to eq(0)
      expect(out_init).to include("Created .hurui.yml")
      expect(File.exist?(File.join(dir, ".hurui.yml"))).to be(true)

      out_subj, _, st_subj = run_hurui("subjects", "lib/pricing.rb", chdir: dir)
      expect(st_subj.exitstatus).to eq(0)
      expect(out_subj).to include("Pricing#discount")
      expect(out_subj).to include("Pricing#untouched_method")

      out1, _, st1 = run_hurui("run", "lib/pricing.rb", "--incremental", "--format", "json", "--no-progress", chdir: dir)
      expect(st1.exitstatus).to eq(0)
      expect(JSON.parse(out1).dig("summary", "cached")).to eq(0)

      out2, _, st2 = run_hurui("run", "lib/pricing.rb", "--incremental", "--format", "json", "--no-progress", chdir: dir)
      expect(st2.exitstatus).to eq(0)
      d2 = JSON.parse(out2)
      expect(d2.dig("summary", "cached")).to eq(d2.dig("summary", "total"))

      out_p, _, st_p = run_hurui("run", "lib/pricing.rb", "--probe-first", "--no-skip-uncovered", "--format", "json", "--no-progress", chdir: dir)
      expect(st_p.exitstatus).to eq(0)
      dp = JSON.parse(out_p)
      expect(dp["survived"].any? { |survivor| !survivor["implied_by"].nil? }).to be(true)
    end
  end

  it "handles OS-level timeouts cleanly without breaking neighboring mutations in the same batch" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "spec"))
      File.write(File.join(dir, "spec/spec_helper.rb"), "$LOAD_PATH.unshift(File.expand_path('../lib', __dir__))\n")

      File.write(File.join(dir, "lib/looper.rb"), <<~RUBY)
        class Looper
          def count_up(n)
            i = 0
            while i < n
              i += 1
            end
            i
          end
        end
      RUBY

      File.write(File.join(dir, "spec/looper_spec.rb"), <<~RUBY)
        require_relative "spec_helper"
        require "looper"
        RSpec.describe Looper do
          it "counts up to n" do
            expect(described_class.new.count_up(5)).to eq(5)
          end
        end
      RUBY

      out, err, status = run_hurui("run", "lib/looper.rb", "-t", "0.4", "-j", "2", "--format", "json", "--no-progress", chdir: dir)
      expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"

      data = JSON.parse(out)
      expect(data.dig("summary", "timeouts")).to be >= 1
      expect(data.dig("summary", "killed")).to be >= 1
      expect(data.dig("summary", "errors")).to eq(0)
    end
  end

  it "recovers from worker state poisoning via $__hurui_m = 0 self-healing probe (zero false kills)" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "spec"))
      File.write(File.join(dir, "spec/spec_helper.rb"), "$LOAD_PATH.unshift(File.expand_path('../lib', __dir__))\n")

      File.write(File.join(dir, "lib/poisoner.rb"), <<~RUBY)
        class Poisoner
          $poison_flag = false

          def step(x)
            $poison_flag = true if x == 999
            x + 1
          end
        end
      RUBY

      File.write(File.join(dir, "spec/poisoner_spec.rb"), <<~RUBY)
        require_relative "spec_helper"
        require "poisoner"
        RSpec.describe Poisoner do
          it "fails if global flag was poisoned" do
            expect($poison_flag).to be(false)
            expect(described_class.new.step(1)).to eq(2)
          end
        end
      RUBY

      out, err, status = run_hurui("run", "lib/poisoner.rb", "-j", "1", "--format", "json", "--no-progress", chdir: dir)
      expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"
      data = JSON.parse(out)
      expect(data.dig("summary", "killed")).to be >= 1
      expect(data.dig("summary", "errors")).to eq(0)
    end
  end

  it "supports --since Git diff targeting" do
    Dir.mktmpdir do |dir|
      create_sample_project(dir)
      system("git", "init", "-q", chdir: dir)
      system("git", "add", ".", chdir: dir)
      system("git", "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "init", chdir: dir)

      File.write(File.join(dir, "lib/pricing.rb"), File.read(File.join(dir, "lib/pricing.rb")).sub("20 : 10", "25 : 10"))
      File.write(File.join(dir, "spec/pricing_spec.rb"), File.read(File.join(dir, "spec/pricing_spec.rb")).sub("eq(40)", "eq(50)"))

      out, err, status = run_hurui("run", "--since", "HEAD", "--format", "json", "--no-progress", chdir: dir)
      expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"
      data = JSON.parse(out)
      expect(data.dig("summary", "uncovered")).to eq(0)
      expect(data.dig("summary", "total")).to be_between(2, 12)
      expect(data.dig("summary", "killed")).to eq(data.dig("summary", "total"))
    end
  end

  it "runs before(:suite) hooks, keeps JSON stdout clean from noisy loggers, and covers multiline continuation lines" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "spec"))

      File.write(File.join(dir, "spec/spec_helper.rb"), <<~RUBY)
        $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
        puts "NOISY_PRELOAD_LOG_TO_STDOUT"
        RSpec.configure do |config|
          config.before(:suite) { $hurui_suite_hook_ran = true }
        end
      RUBY

      File.write(File.join(dir, "lib/multiline_svc.rb"), <<~RUBY)
        module MultilineSvc
          module_function

          def build(a, b)
            puts "NOISY_WORKER_LOG_TO_STDOUT"
            {
              sum: a + b,
              diff: a - b
            }
          end
        end
      RUBY

      File.write(File.join(dir, "spec/multiline_svc_spec.rb"), <<~RUBY)
        require "spec_helper"
        require "multiline_svc"
        RSpec.describe MultilineSvc do
          it "requires before(:suite) hook and checks multiline hash values" do
            expect($hurui_suite_hook_ran).to be(true)
            res = described_class.build(10, 3)
            expect(res[:sum]).to eq(13)
            expect(res[:diff]).to eq(7)
          end
        end
      RUBY

      out, err, status = run_hurui("run", "lib/multiline_svc.rb", "-j", "2", "--format", "json", "--no-progress", chdir: dir)
      expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"

      data = JSON.parse(out)
      expect(data["baseline_failed"]).to be(false)
      expect(data.dig("summary", "uncovered")).to eq(0)
      expect(data.dig("summary", "errors")).to eq(0)
      expect(data.dig("summary", "killed")).to be >= 2
    end
  end

  it "resolves examples included via it_behaves_like from external shared_examples files" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "spec/support"))

      File.write(File.join(dir, "spec/spec_helper.rb"), <<~RUBY)
        $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
        require_relative "support/shared_greeter"
      RUBY

      File.write(File.join(dir, "lib/greeter.rb"), <<~RUBY)
        class Greeter
          def greet(name)
            "Hello, \#{name}!"
          end
        end
      RUBY

      File.write(File.join(dir, "spec/support/shared_greeter.rb"), <<~RUBY)
        RSpec.shared_examples "a greeter" do
          it "greets by name" do
            expect(subject.greet("World")).to eq("Hello, World!")
          end
        end
      RUBY

      File.write(File.join(dir, "spec/greeter_spec.rb"), <<~RUBY)
        require "spec_helper"
        require "greeter"
        RSpec.describe Greeter do
          subject { described_class.new }
          it_behaves_like "a greeter"
        end
      RUBY

      out, err, status = run_hurui("run", "lib/greeter.rb", "--spec", "spec/greeter_spec.rb", "-j", "2", "--format", "json", "--no-progress", chdir: dir)
      expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"

      data = JSON.parse(out)
      expect(data["baseline_failed"]).to be(false)
      expect(data.dig("summary", "unresolved")).to eq(0)
      expect(data.dig("summary", "errors")).to eq(0)
      expect(data.dig("summary", "killed")).to be >= 1
    end
  end

  it "runs before(:all)/after(:all) once per declaring group and propagates before(:all) ivars" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "spec"))

      File.write(File.join(dir, "spec/spec_helper.rb"), "$LOAD_PATH.unshift(File.expand_path('../lib', __dir__))\n")

      File.write(File.join(dir, "lib/checker.rb"), <<~RUBY)
        class Checker
          def valid_length?(str, max)
            str.length <= max
          end
        end
      RUBY

      File.write(File.join(dir, "spec/checker_spec.rb"), <<~RUBY)
        require "spec_helper"
        require "checker"

        class TempFixtureConst
          MAX = 5
        end

        RSpec.describe Checker do
          before(:all) do
            @shared_limit = TempFixtureConst::MAX
          end

          after(:all) do
            Object.send(:remove_const, :TempFixtureConst) if defined?(TempFixtureConst)
          end

          context "when within limit" do
            it "returns true" do
              expect(TempFixtureConst::MAX).to eq(5)
              expect(described_class.new.valid_length?("abc", @shared_limit)).to be(true)
              expect(described_class.new.valid_length?("abcde", @shared_limit)).to be(true)
            end
          end

          context "when over limit" do
            it "returns false" do
              expect(TempFixtureConst::MAX).to eq(5)
              expect(described_class.new.valid_length?("abcdef", @shared_limit)).to be(false)
            end
          end
        end
      RUBY

      out, err, status = run_hurui("run", "lib/checker.rb", "--spec", "spec/checker_spec.rb", "-j", "2", "--format", "json", "--no-progress", chdir: dir)
      expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"

      data = JSON.parse(out)
      expect(data["baseline_failed"]).to be(false)
      expect(data.dig("summary", "errors")).to eq(0)
      expect(data.dig("summary", "killed")).to eq(data.dig("summary", "total"))
    end
  end

  it "short-circuits cleanly when all mutations are uncovered without spawning workers" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "spec"))
      File.write(File.join(dir, "spec/spec_helper.rb"), "$LOAD_PATH.unshift(File.expand_path('../lib', __dir__))\n")

      File.write(File.join(dir, "lib/unused.rb"), <<~RUBY)
        class Unused
          def dead_code(x)
            x + 1
          end
        end
      RUBY

      File.write(File.join(dir, "spec/unused_spec.rb"), <<~RUBY)
        require "spec_helper"
        require "unused"
        RSpec.describe Unused do
          it "passes without calling dead_code" do
            expect(described_class).to be_a(Class)
          end
        end
      RUBY

      out, err, status = run_hurui("run", "lib/unused.rb", "--incremental", "--format", "json", "--no-progress", chdir: dir)
      expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"
      data = JSON.parse(out)
      expect(data.dig("summary", "total")).to be >= 2
      expect(data.dig("summary", "uncovered")).to eq(data.dig("summary", "total"))
      expect(data.dig("summary", "errors")).to eq(0)

      out2, err2, status2 = run_hurui("run", "lib/unused.rb", "--incremental", "--format", "json", "--no-progress", chdir: dir)
      expect(status2.exitstatus).to eq(0), "stderr: #{err2}\nstdout: #{out2}"
      data2 = JSON.parse(out2)
      expect(data2.dig("summary", "cached")).to eq(data2.dig("summary", "total"))
      expect(data2.dig("summary", "uncovered")).to eq(data2.dig("summary", "total"))
    end
  end

  it "carries --fail-fast survivor counts from the probe wave to the regular wave under --probe-first" do
    Dir.mktmpdir do |dir|
      create_sample_project(dir)

      out, err, status = run_hurui(
        "run", "lib/pricing.rb",
        "--probe-first", "--no-skip-uncovered", "--fail-fast", "1", "-j", "1",
        "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(status.exitstatus).to eq(1), "stderr: #{err}\nstdout: #{out}"
      data = JSON.parse(out)
      expect(data["fail_fast_triggered"]).to be(true)
      expect(data["passed"]).to be(false)
      expect(data.dig("summary", "errors")).to eq(0)
      expect(data.dig("summary", "survived")).to be >= 1
      expect(data.dig("summary", "killed")).to be <= 1
    end
  end

  it "creates nested --output directories cleanly" do
    Dir.mktmpdir do |dir|
      create_sample_project(dir)

      nested_out = File.join(dir, "tmp/nested/reports/out.json")
      _out, err, status = run_hurui(
        "run", "lib/pricing.rb",
        "-j", "1", "--format", "json", "--output", nested_out, "--no-progress",
        chdir: dir
      )
      expect(status.exitstatus).to eq(0), "stderr: #{err}"
      expect(File.exist?(nested_out)).to be(true)
      data = JSON.parse(File.read(nested_out))
      expect(data.dig("summary", "killed")).to be > 10
      expect(data.dig("summary", "errors")).to eq(0)
    end
  end

  it "keeps incremental cache hits across unrelated line shifts and supports git diff.noprefix + untracked files" do
    Dir.mktmpdir do |dir|
      create_sample_project(dir)

      _out1, err1, st1 = run_hurui("run", "lib/pricing.rb", "--incremental", "--format", "json", "--no-progress", chdir: dir)
      expect(st1.exitstatus).to eq(0), "stderr: #{err1}"

      pricing_path = File.join(dir, "lib/pricing.rb")
      File.write(pricing_path, "# Extra header comment\n#{File.read(pricing_path)}")

      out2, err2, st2 = run_hurui("run", "lib/pricing.rb", "--incremental", "--format", "json", "--no-progress", chdir: dir)
      expect(st2.exitstatus).to eq(0), "stderr: #{err2}"
      data2 = JSON.parse(out2)
      expect(data2.dig("summary", "cached")).to eq(data2.dig("summary", "total"))

      system("git", "init", "-q", chdir: dir)
      system("git", "config", "diff.noprefix", "true", chdir: dir)
      system("git", "add", ".", chdir: dir)
      system("git", "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "init", chdir: dir)

      File.write(pricing_path, File.read(pricing_path).sub("20 : 10", "25 : 10"))
      File.write(File.join(dir, "spec/pricing_spec.rb"), File.read(File.join(dir, "spec/pricing_spec.rb")).sub("eq(40)", "eq(50)"))

      File.write(File.join(dir, "lib/new_helper.rb"), "class NewHelper\n  def inc(x)\n    x + 1\n  end\nend\n")
      File.write(File.join(dir, "spec/new_helper_spec.rb"), <<~RUBY)
        require "spec_helper"
        require "new_helper"
        RSpec.describe NewHelper do
          it "increments" do
            expect(described_class.new.inc(2)).to eq(3)
          end
        end
      RUBY

      out_git, err_git, st_git = run_hurui("run", "--since", "HEAD", "--format", "json", "--no-progress", chdir: dir)
      expect(st_git.exitstatus).to eq(0), "stderr: #{err_git}\nstdout: #{out_git}"
      data_git = JSON.parse(out_git)
      expect(data_git.dig("summary", "killed")).to be >= 4
      expect(data_git.dig("summary", "errors")).to eq(0)
    end
  end

  it "exposes Hurui.run, Hurui.subjects, and standalone Hurui::RakeTask as clean public Ruby APIs" do
    require "hurui/rake_task"
    expect(Hurui.operators).to include(:comparison_operator, :arithmetic_operator)
    expect(Hurui.reporters).to include(:text, :json, :html, :github)

    Dir.mktmpdir do |dir|
      create_sample_project(dir)
      subjects = Hurui.subjects("lib/pricing.rb", root: dir)
      expect(subjects.map(&:name)).to eq(["Pricing#discount", "Pricing#untouched_method"])
      expect(subjects.first).to be_a(Hurui::Subject)
      expect(subjects.first).to be_frozen

      base_cfg = Hurui::Config.new(root: dir, target_files: ["lib/pricing.rb"], spec_files: ["spec/pricing_spec.rb"], jobs: 1, reporting: { progress: false })
      fake_integration = Class.new(Hurui::Integration::Base) do
        def load_specs(_spec_files) = 0
        def run_baseline_isolated(target_files:) = !target_files.nil? # rubocop:disable Naming/PredicateMethod
        def run_mutation(_mutation, spec_files:, **) = Hurui::Integration::MutationOutcome.new(status: :killed, killing_test: spec_files.first, examples_run: 1)
      end.new
      report = Hurui.run(base_cfg, min_score: 0.9, integration: fake_integration)
      expect(report.total).to be > 0
      expect(report.killed).to eq(report.total)
      expect(report.passed?).to be(true)
      expect(report.min_score).to eq(0.9)

      failing_baseline = Class.new(Hurui::Integration::Base) do
        def load_specs(_spec_files) = 0
        def run_baseline_isolated(target_files:) = target_files.nil? # rubocop:disable Naming/PredicateMethod
      end.new
      failed_report = Hurui.run(base_cfg, integration: failing_baseline)
      expect(failed_report.baseline_failed?).to be(true)
      expect(failed_report.baseline_error).to include("Baseline test suite failed")
    end

    lib_dir = File.expand_path("../../lib", __dir__)
    out_rt, err_rt, st_rt = Open3.capture3(
      RbConfig.ruby, "-I", lib_dir, "-rhurui/rake_task", "-e", "puts Hurui::CLI.name"
    )
    expect(st_rt.exitstatus).to eq(0), "stderr: #{err_rt}"
    expect(out_rt.strip).to eq("Hurui::CLI")

    rake_app = Rake::Application.new
    prev_app = Rake.application
    begin
      Rake.application = rake_app
      Hurui::RakeTask.new(:hurui_test_task) { |task| task.options = ["--version"] }
      task_obj = rake_app.lookup(:hurui_test_task)
      expect(task_obj).not_to be_nil
      expect { task_obj.invoke }.to output(/hurui #{Regexp.escape(Hurui::VERSION)}/).to_stdout_from_any_process
    ensure
      Rake.application = prev_app
    end
  end

  it "loads custom reporters and custom operators via --require and .hurui.yml require:" do
    Dir.mktmpdir do |dir|
      create_sample_project(dir)
      File.write(File.join(dir, "hurui_plugin.rb"), <<~RUBY)
        class CustomSummaryReporter < Hurui::Reporter::Base
          def structured? = true

          def render(report, color: false)
            _ = color
            "CUSTOM_PLUGIN_REPORT total=\#{report.total} killed=\#{report.killed}\\n"
          end
        end

        Hurui.register_reporter(:custom_plugin, CustomSummaryReporter)
        Hurui.register_operator(:plugin_const_zero) do |def_node, ctx|
          ctx.emit_node(def_node.body, "0", whole_body: true) if def_node.body
        end
      RUBY

      out, err, status = run_hurui(
        "run", "lib/pricing.rb",
        "-r", "hurui_plugin.rb",
        "--format", "custom_plugin",
        "--enable-operators", "plugin_const_zero",
        "--no-progress",
        chdir: dir
      )
      expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"
      expect(out).to include("CUSTOM_PLUGIN_REPORT total=2")

      File.write(File.join(dir, ".hurui.yml"), <<~YAML)
        require:
          - hurui_plugin.rb
        reporting:
          format: custom_plugin
        mutation:
          enable_operators:
            - plugin_const_zero
      YAML
      out_yml, err_yml, st_yml = run_hurui("run", "lib/pricing.rb", "--no-progress", chdir: dir)
      expect(st_yml.exitstatus).to eq(0), "stderr: #{err_yml}\nstdout: #{out_yml}"
      expect(out_yml).to include("CUSTOM_PLUGIN_REPORT total=2")
    end
  end
end
