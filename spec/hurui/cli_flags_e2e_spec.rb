# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "open3"
require "rake"
require "tmpdir"
require "hurui/rake_task"

RSpec.describe "Hurui CLI Flags & Subcommands End-to-End" do
  let(:exe) { File.expand_path("../../exe/hurui", __dir__) }

  def run_hurui(*args, chdir:, env: {}, stdin_data: nil)
    opts = { chdir: chdir }
    opts[:stdin_data] = stdin_data unless stdin_data.nil?
    Open3.capture3(env, RbConfig.ruby, exe, *args, **opts)
  end

  def write_project_file(dir, rel_path, content)
    full = File.join(dir, rel_path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
    full
  end

  def create_calc_project(dir)
    write_project_file(dir, "spec/spec_helper.rb", "$LOAD_PATH.unshift(File.expand_path(\"../lib\", __dir__))\n")
    write_project_file(dir, "lib/calc.rb", <<~RUBY)
      # frozen_string_literal: true

      class Calc
        def add(left, right)
          left + right
        end

        def sub(left, right)
          left - right
        end

        def untouched(value)
          value * 2
        end
      end
    RUBY
    write_project_file(dir, "spec/calc_spec.rb", <<~RUBY)
      # frozen_string_literal: true

      require_relative "spec_helper"
      require "calc"

      RSpec.describe Calc do
        subject(:calc) { described_class.new }

        it "adds two numbers" do
          expect(calc.add(2, 3)).to eq(5)
        end

        it "subtracts two numbers" do
          expect(calc.sub(10, 4)).to eq(6)
        end
      end
    RUBY
  end

  it "executes mutations under --no-baseline including when baseline specs would fail" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)

      out, err, status = run_hurui("run", "lib/calc.rb", "--no-baseline", "--target", "Calc#add", "--format", "json", "--no-progress", chdir: dir)
      expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"
      data = JSON.parse(out)
      expect(data["baseline_failed"]).to be(false)
      expect(data.dig("summary", "total")).to be >= 4
      expect(data.dig("summary", "killed")).to eq(data.dig("summary", "total"))
      expect(data.dig("summary", "uncovered")).to eq(0)

      write_project_file(dir, "spec/calc_spec.rb", <<~RUBY)
        require_relative "spec_helper"
        require "calc"
        RSpec.describe Calc do
          it "adds two numbers" do
            expect(described_class.new.add(2, 3)).to eq(5)
          end

          it "intentionally fails baseline" do
            expect(1).to eq(2)
          end
        end
      RUBY

      out_base_fail, _, st_base_fail = run_hurui("run", "lib/calc.rb", "--baseline", "--target", "Calc#add", "--format", "json", "--no-progress", chdir: dir)
      expect(st_base_fail.exitstatus).to eq(1)
      expect(JSON.parse(out_base_fail)["baseline_failed"]).to be(true)

      out_no_base, err_no_base, st_no_base = run_hurui("run", "lib/calc.rb", "--no-baseline", "--target", "Calc#add", "--format", "json", "--no-progress", chdir: dir)
      expect(st_no_base.exitstatus).to eq(0), "stderr: #{err_no_base}\nstdout: #{out_no_base}"
      no_base_data = JSON.parse(out_no_base)
      expect(no_base_data["baseline_failed"]).to be(false)
      expect(no_base_data.dig("summary", "killed")).to be >= 1
    end
  end

  it "supports --color, --no-color, NO_COLOR, --include-killed, --quiet, and --debug" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)

      out_color, err_color, st_color = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "--color", "--no-progress", chdir: dir)
      expect(st_color.exitstatus).to eq(0), "stderr: #{err_color}"
      expect(out_color).to include("\e[")
      expect(out_color).to include("PASS")

      out_no_color, _, st_no_color = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "--no-color", "--no-progress", chdir: dir)
      expect(st_no_color.exitstatus).to eq(0)
      expect(out_no_color).not_to include("\e[")

      out_env_no_color, _, st_env_no_color = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "--no-progress", chdir: dir, env: { "NO_COLOR" => "1" })
      expect(st_env_no_color.exitstatus).to eq(0)
      expect(out_env_no_color).not_to include("\e[")

      out_killed, _, st_killed = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "--include-killed", "--no-progress", chdir: dir)
      expect(st_killed.exitstatus).to eq(0)
      expect(out_killed).to include("Killed (")

      out_quiet, _, st_quiet = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "--quiet", "--no-progress", chdir: dir)
      expect(st_quiet.exitstatus).to eq(0)
      expect(out_quiet).to eq("")

      out_quiet_json, _, st_quiet_json = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "--quiet", "--format", "json", "--no-progress", chdir: dir)
      expect(st_quiet_json.exitstatus).to eq(0)
      expect(JSON.parse(out_quiet_json).dig("summary", "killed")).to be >= 4

      write_project_file(dir, "lib/noisy.rb", "class Noisy\n  def calc(val)\n    warn 'WORKER_DEBUG_STDERR'\n    val + 1\n  end\nend\n")
      write_project_file(dir, "spec/noisy_spec.rb", <<~RUBY)
        require_relative "spec_helper"
        require "noisy"
        RSpec.describe Noisy do
          it "computes" do
            expect(described_class.new.calc(2)).to eq(3)
          end
        end
      RUBY
      _out_dbg, err_dbg, st_dbg = run_hurui("run", "lib/noisy.rb", "--debug", "-j", "1", "--format", "json", "--no-progress", chdir: dir)
      expect(st_dbg.exitstatus).to eq(0)
      expect(err_dbg).to include("WORKER_DEBUG_STDERR")
    end
  end

  it "supports --profile, --light, --enable-operators, --disable-operators, --skip-sites, and --jobs validation" do
    Dir.mktmpdir do |dir|
      write_project_file(dir, "spec/spec_helper.rb", "$LOAD_PATH.unshift(File.expand_path(\"../lib\", __dir__))\n")
      write_project_file(dir, "lib/matcher.rb", <<~RUBY)
        class Matcher
          def classify(val)
            msg = <<~TXT
              labeled
            TXT
            return :low if val < 10

            msg.length + val
          end
        end
      RUBY
      write_project_file(dir, "spec/matcher_spec.rb", <<~RUBY)
        require_relative "spec_helper"
        require "matcher"
        RSpec.describe Matcher do
          it "classifies low and high values" do
            expect(described_class.new.classify(5)).to eq(:low)
            expect(described_class.new.classify(10)).to eq(18)
          end
        end
      RUBY

      out_def, err_def, st_def = run_hurui("run", "lib/matcher.rb", "--profile", "default", "-j", "2", "--format", "json", "--no-progress", chdir: dir)
      expect(st_def.exitstatus).to eq(0), "stderr: #{err_def}"
      def_total = JSON.parse(out_def).dig("summary", "total")

      out_light, err_light, st_light = run_hurui("run", "lib/matcher.rb", "--light", "-j", "1", "--format", "json", "--no-progress", chdir: dir)
      expect(st_light.exitstatus).to eq(0), "stderr: #{err_light}"
      expect(JSON.parse(out_light).dig("summary", "total")).to be < def_total

      out_only, _, st_only = run_hurui("run", "lib/matcher.rb", "--enable-operators", "comparison_operator", "--format", "json", "--no-progress", chdir: dir)
      expect(st_only.exitstatus).to eq(0)
      expect(JSON.parse(out_only).dig("summary", "total")).to eq(2)

      out_skip, _, st_skip = run_hurui(
        "run", "lib/matcher.rb", "--skip-sites", "heredocs",
        "--disable-operators", "symbol_literal", "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_skip.exitstatus).to eq(0)
      expect(JSON.parse(out_skip).dig("summary", "total")).to be < def_total

      _out_bad_j, err_bad_j, st_bad_j = run_hurui("run", "lib/matcher.rb", "-j", "0", chdir: dir)
      expect(st_bad_j.exitstatus).to eq(2)
      expect(err_bad_j).to include("jobs")
    end
  end

  it "supports --preload, --no-preload, --spec-dir, --spec-pattern, and --fallback-full-suite" do
    Dir.mktmpdir do |dir|
      write_project_file(dir, "spec/custom_preload.rb", "$LOAD_PATH.unshift(File.expand_path(\"../lib\", __dir__))\n$custom_preloaded = true\n")
      write_project_file(dir, "lib/doubler.rb", "class Doubler\n  def run(val)\n    val * 2\n  end\nend\n")
      write_project_file(dir, "custom_specs/alt_spec.rb", <<~RUBY)
        require "doubler"
        RSpec.describe Doubler do
          it "doubles via custom preload and spec dir" do
            expect($custom_preloaded).to be(true)
            expect(described_class.new.run(4)).to eq(8)
          end
        end
      RUBY

      out_custom, err_custom, st_custom = run_hurui(
        "run", "lib/doubler.rb",
        "--preload", "spec/custom_preload.rb",
        "--spec-dir", "custom_specs",
        "--spec-pattern", "custom_specs/*_spec.rb",
        "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_custom.exitstatus).to eq(0), "stderr: #{err_custom}\nstdout: #{out_custom}"
      expect(JSON.parse(out_custom).dig("summary", "killed")).to be >= 2

      write_project_file(dir, "spec/unrelated_spec.rb", <<~RUBY)
        require_relative "../lib/doubler"
        RSpec.describe Doubler do
          it "doubles without preload" do
            expect(described_class.new.run(5)).to eq(10)
          end
        end
      RUBY

      out_fb, err_fb, st_fb = run_hurui(
        "run", "lib/doubler.rb",
        "--no-preload", "--fallback-full-suite", "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_fb.exitstatus).to eq(0), "stderr: #{err_fb}\nstdout: #{out_fb}"
      expect(JSON.parse(out_fb).dig("summary", "killed")).to be >= 2

      out_no_fb, _, st_no_fb = run_hurui(
        "run", "lib/doubler.rb",
        "--no-preload", "--no-fallback-full-suite", "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_no_fb.exitstatus).to eq(1)
      expect(JSON.parse(out_no_fb).dig("summary", "unresolved")).to be >= 1
    end
  end

  it "supports --stdin for run and subjects (including line ranges) and exits 2 on empty stdin" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)

      out_subj, err_subj, st_subj = run_hurui("subjects", "--stdin", chdir: dir, stdin_data: "lib/calc.rb:4-6\n")
      expect(st_subj.exitstatus).to eq(0), "stderr: #{err_subj}"
      expect(out_subj).to include("Calc#add")
      expect(out_subj).not_to include("Calc#sub")

      out_run, err_run, st_run = run_hurui("run", "--stdin", "--format", "json", "--no-progress", chdir: dir, stdin_data: "lib/calc.rb:4-6\n")
      expect(st_run.exitstatus).to eq(0), "stderr: #{err_run}\nstdout: #{out_run}"
      data = JSON.parse(out_run)
      expect(data.dig("summary", "killed")).to eq(data.dig("summary", "total"))

      _out_empty, err_empty, st_empty = run_hurui("run", "--stdin", chdir: dir, stdin_data: "  \n")
      expect(st_empty.exitstatus).to eq(2)
      expect(err_empty).to include("no target files specified")
    end
  end

  it "supports --format github annotations, --no-copy-worker-databases, --pg-maintenance-db, and --timeout-factor" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)

      out_gh, err_gh, st_gh = run_hurui(
        "run", "lib/calc.rb",
        "--format", "github",
        "--no-copy-worker-databases",
        "--pg-maintenance-db", "postgres",
        "--timeout-factor", "8.0",
        "--no-progress",
        chdir: dir
      )
      expect(st_gh.exitstatus).to eq(0), "stderr: #{err_gh}\nstdout: #{out_gh}"
      expect(out_gh).to include("::warning ")
      expect(out_gh).to include("::notice title=Hurui Mutation Report::")
    end
  end

  it "runs Hurui::RakeTask in subprocess and in-process modes with fail_on_error and verbose options" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)
      rake_app = Rake::Application.new
      prev_app = Rake.application

      begin
        Rake.application = rake_app
        Dir.chdir(dir) do
          Hurui::RakeTask.new(:e2e_subproc) do |task|
            task.options = ["run", "lib/calc.rb", "--target", "Calc#add", "--format", "json", "--no-progress"]
            task.verbose = true
          end
          Hurui::RakeTask.new(:e2e_in_proc) do |task|
            task.options = ["subjects", "lib/calc.rb", "--format", "json"]
            task.in_process = true
          end
          Hurui::RakeTask.new(:e2e_fail_abort) do |task|
            task.options = ["run", "lib/calc.rb", "--min-score", "1.0", "--quiet"]
            task.fail_on_error = true
          end
          Hurui::RakeTask.new(:e2e_fail_ignore) do |task|
            task.options = ["run", "lib/calc.rb", "--min-score", "1.0", "--quiet"]
            task.fail_on_error = false
          end

          expect { rake_app[:e2e_subproc].invoke }
            .to output(/"killed":/).to_stdout_from_any_process
            .and output(%r{exe/hurui}).to_stderr_from_any_process

          expect { rake_app[:e2e_in_proc].invoke }
            .to output(/Calc#add/).to_stdout

          expect { rake_app[:e2e_fail_abort].invoke }
            .to raise_error(SystemExit)
            .and output(/Hurui failed with exit status 1/).to_stderr

          expect { rake_app[:e2e_fail_ignore].invoke }
            .not_to raise_error
        end
      ensure
        Rake.application = prev_app
      end
    end
  end
end
