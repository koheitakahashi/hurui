# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "hurui/rake_task"

RSpec.describe "Hurui CLI Flags & Subcommands End-to-End" do
  let(:exe) { File.expand_path("../exe/hurui", __dir__) }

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

  def create_looper_project(dir)
    write_project_file(dir, "spec/spec_helper.rb", "$LOAD_PATH.unshift(File.expand_path(\"../lib\", __dir__))\n")
    write_project_file(dir, "lib/looper.rb", <<~RUBY)
      # frozen_string_literal: true

      class Looper
        def count_up(limit)
          idx = 0
          while idx < limit
            idx += 1
          end
          idx
        end
      end
    RUBY
    write_project_file(dir, "spec/looper_spec.rb", <<~RUBY)
      # frozen_string_literal: true

      require_relative "spec_helper"
      require "looper"

      RSpec.describe Looper do
        it "counts up to limit" do
          expect(described_class.new.count_up(5)).to eq(5)
        end
      end
    RUBY
  end

  def init_git_repo(dir)
    system("git", "init", "-q", chdir: dir)
    system("git", "add", ".", chdir: dir)
    system(
      "git", "-c", "user.name=Test", "-c", "user.email=test@example.com",
      "-c", "commit.gpgsign=false", "commit", "-q", "-m", "init",
      chdir: dir
    )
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

  it "forces ANSI colors with --color, disables them with --no-color, and honors NO_COLOR" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)

      out_color, err_color, st_color = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "--color", "--no-progress", chdir: dir)
      expect(st_color.exitstatus).to eq(0), "stderr: #{err_color}"
      expect(out_color).to include("\e[")
      expect(out_color).to include("PASS")

      out_no_color, _, st_no_color = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "--no-color", "--no-progress", chdir: dir)
      expect(st_no_color.exitstatus).to eq(0)
      expect(out_no_color).not_to include("\e[")
      expect(out_no_color).to include("PASS")

      out_env, _, st_env = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "--no-progress", chdir: dir, env: { "NO_COLOR" => "1" })
      expect(st_env.exitstatus).to eq(0)
      expect(out_env).not_to include("\e[")
    end
  end

  it "includes killed mutations with -v / --verbose / --include-killed and omits them with --no-verbose" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)

      out_short, err_short, st_short = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "-v", "--no-color", "--no-progress", chdir: dir)
      expect(st_short.exitstatus).to eq(0), "stderr: #{err_short}"
      expect(out_short).to include("Killed (")
      expect(out_short).to include("[KILLED] Calc#add")

      out_json_v, _, st_json_v = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "--verbose", "--format", "json", "--no-progress", chdir: dir)
      expect(st_json_v.exitstatus).to eq(0)
      data_v = JSON.parse(out_json_v)
      expect(data_v["killed"]).to be_an(Array)
      expect(data_v["killed"].length).to eq(data_v.dig("summary", "killed"))

      out_no_v, _, st_no_v = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "--include-killed", "--no-verbose", "--format", "json", "--no-progress", chdir: dir)
      expect(st_no_v.exitstatus).to eq(0)
      expect(JSON.parse(out_no_v)).not_to have_key("killed")
    end
  end

  it "suppresses non-error output with -q / --quiet while preserving exit codes and JSON output" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)

      out_pass, err_pass, st_pass = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "-q", chdir: dir)
      expect(st_pass.exitstatus).to eq(0), "stderr: #{err_pass}"
      expect(out_pass).to eq("")

      out_fail, _, st_fail = run_hurui("run", "lib/calc.rb", "--min-score", "1.0", "--quiet", chdir: dir)
      expect(st_fail.exitstatus).to eq(1)
      expect(out_fail).to eq("")

      report_file = File.join(dir, "tmp/quiet_report.txt")
      out_file, _, st_file = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "--quiet", "--output", report_file, chdir: dir)
      expect(st_file.exitstatus).to eq(0)
      expect(out_file).to eq("")
      expect(File.read(report_file)).to include("PASS")

      out_json, _, st_json = run_hurui("run", "lib/calc.rb", "--target", "Calc#add", "--quiet", "--format", "json", chdir: dir)
      expect(st_json.exitstatus).to eq(0)
      expect(JSON.parse(out_json).dig("summary", "killed")).to be >= 1

      out_subj_q, _, st_subj_q = run_hurui("subjects", "lib/calc.rb", "-q", chdir: dir)
      expect(st_subj_q.exitstatus).to eq(0)
      expect(out_subj_q).to include("Calc#add")
      expect(out_subj_q).not_to include("Total:")
    end
  end

  it "emits worker stderr and error backtraces under --debug" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)
      write_project_file(dir, "lib/noisy.rb", <<~RUBY)
        class Noisy
          def compute(val)
            warn "WORKER_STDERR_MARKER"
            val + 1
          end
        end
      RUBY
      write_project_file(dir, "spec/noisy_spec.rb", <<~RUBY)
        require_relative "spec_helper"
        require "noisy"
        RSpec.describe Noisy do
          it "computes" do
            expect(described_class.new.compute(2)).to eq(3)
          end
        end
      RUBY

      _out_plain, err_plain, st_plain = run_hurui("run", "lib/noisy.rb", "-j", "1", "--no-baseline", "--no-progress", chdir: dir)
      expect(st_plain.exitstatus).to eq(0)
      expect(err_plain).not_to include("WORKER_STDERR_MARKER")

      _out_dbg, err_dbg, st_dbg = run_hurui("run", "lib/noisy.rb", "-j", "1", "--no-baseline", "--debug", "--no-progress", chdir: dir)
      expect(st_dbg.exitstatus).to eq(0)
      expect(err_dbg).to include("WORKER_STDERR_MARKER")

      _out_err, err_bt, st_err = run_hurui("run", "lib/does_not_exist.rb", "--debug", chdir: dir)
      expect(st_err.exitstatus).to eq(2)
      expect(err_bt).to include("Target file not found")
      expect(err_bt).to include("lib/hurui/")
    end
  end

  it "supports -j / --jobs for single and multi-worker runs and rejects invalid worker counts" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)

      out_one, err_one, st_one = run_hurui("run", "lib/calc.rb", "-j", "1", "--format", "json", "--no-progress", chdir: dir)
      expect(st_one.exitstatus).to eq(0), "stderr: #{err_one}"
      data_one = JSON.parse(out_one)

      out_two, err_two, st_two = run_hurui("run", "lib/calc.rb", "--jobs", "2", "--format", "json", "--no-progress", chdir: dir)
      expect(st_two.exitstatus).to eq(0), "stderr: #{err_two}"
      data_two = JSON.parse(out_two)

      expect(data_two.dig("summary", "total")).to eq(data_one.dig("summary", "total"))
      expect(data_two.dig("summary", "killed")).to eq(data_one.dig("summary", "killed"))
      expect(data_two.dig("summary", "errors")).to eq(0)

      _out_zero, err_zero, st_zero = run_hurui("run", "lib/calc.rb", "--jobs", "0", chdir: dir)
      expect(st_zero.exitstatus).to eq(2)
      expect(err_zero).to include("Invalid jobs")
    end
  end

  it "supports --profile default, --profile light, --light, --enable-operators, and --disable-operators" do
    Dir.mktmpdir do |dir|
      write_project_file(dir, "spec/spec_helper.rb", "$LOAD_PATH.unshift(File.expand_path(\"../lib\", __dir__))\n")
      write_project_file(dir, "lib/sample_ops.rb", <<~RUBY)
        class SampleOps
          def evaluate(val)
            return :low if val < 10

            (val + 5).to_s
          end
        end
      RUBY
      write_project_file(dir, "spec/sample_ops_spec.rb", <<~RUBY)
        require_relative "spec_helper"
        require "sample_ops"
        RSpec.describe SampleOps do
          it "evaluates low and high values" do
            expect(described_class.new.evaluate(5)).to eq(:low)
            expect(described_class.new.evaluate(10)).to eq("15")
            expect(described_class.new.evaluate(12)).to eq("17")
          end
        end
      RUBY

      out_def, err_def, st_def = run_hurui("run", "lib/sample_ops.rb", "--profile", "default", "--verbose", "--format", "json", "--no-progress", chdir: dir)
      expect(st_def.exitstatus).to eq(0), "stderr: #{err_def}"
      def_data = JSON.parse(out_def)

      out_light, err_light, st_light = run_hurui("run", "lib/sample_ops.rb", "--light", "--verbose", "--format", "json", "--no-progress", chdir: dir)
      expect(st_light.exitstatus).to eq(0), "stderr: #{err_light}"
      light_data = JSON.parse(out_light)

      out_prof_light, _, st_prof_light = run_hurui("run", "lib/sample_ops.rb", "--profile", "light", "--verbose", "--format", "json", "--no-progress", chdir: dir)
      expect(st_prof_light.exitstatus).to eq(0)
      prof_light_data = JSON.parse(out_prof_light)

      expect(light_data.dig("summary", "total")).to eq(prof_light_data.dig("summary", "total"))
      expect(light_data.dig("summary", "total")).to be < def_data.dig("summary", "total")
      light_ops = (light_data["killed"] + light_data["survived"]).map { |item| item["operator"] }
      expect(light_ops).not_to include("symbol_literal", "call_to_nil")

      out_en, err_en, st_en = run_hurui(
        "run", "lib/sample_ops.rb",
        "--enable-operators", "comparison_operator",
        "--enable-operators", "arithmetic_operator",
        "--verbose", "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_en.exitstatus).to eq(0), "stderr: #{err_en}"
      en_data = JSON.parse(out_en)
      en_ops = (en_data["killed"] + en_data["survived"]).map { |item| item["operator"] }.uniq
      expect(en_ops).to contain_exactly("comparison_operator", "arithmetic_operator")

      out_dis, err_dis, st_dis = run_hurui(
        "run", "lib/sample_ops.rb",
        "--disable-operators", "comparison_operator,arithmetic_operator",
        "--disable-operators", "symbol_literal",
        "--verbose", "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_dis.exitstatus).to eq(0), "stderr: #{err_dis}"
      dis_data = JSON.parse(out_dis)
      dis_ops = (dis_data["killed"] + dis_data["survived"]).map { |item| item["operator"] }
      expect(dis_ops).not_to include("comparison_operator", "arithmetic_operator", "symbol_literal")

      _out_bad_op, err_bad_op, st_bad_op = run_hurui("run", "lib/sample_ops.rb", "--enable-operators", "nonexistent_op", chdir: dir)
      expect(st_bad_op.exitstatus).to eq(2)
      expect(err_bad_op).to include("Unknown mutation operator")

      _out_bad_prof, err_bad_prof, st_bad_prof = run_hurui("run", "lib/sample_ops.rb", "--profile", "extreme", chdir: dir)
      expect(st_bad_prof.exitstatus).to eq(2)
      expect(err_bad_prof).to include("Invalid profile")
    end
  end

  it "supports --skip-heredoc-literals, --no-skip-heredoc-literals, and --skip-sites" do
    Dir.mktmpdir do |dir|
      write_project_file(dir, "spec/spec_helper.rb", "$LOAD_PATH.unshift(File.expand_path(\"../lib\", __dir__))\n")
      write_project_file(dir, "lib/heredoc_svc.rb", <<~RUBY)
        class HeredocSvc
          def render(logger)
            logger.info("rendering")
            puts "debug line"
            <<~TEXT
              Hello from heredoc
            TEXT
          end
        end
      RUBY
      write_project_file(dir, "spec/heredoc_svc_spec.rb", <<~RUBY)
        require_relative "spec_helper"
        require "heredoc_svc"
        RSpec.describe HeredocSvc do
          it "renders heredoc text" do
            stub_logger = Struct.new(:messages) { def info(msg) = messages << msg }.new([])
            expect(described_class.new.render(stub_logger)).to eq("Hello from heredoc\\n")
          end
        end
      RUBY

      out_with, err_with, st_with = run_hurui(
        "run", "lib/heredoc_svc.rb",
        "--enable-operators", "string_literal",
        "--no-skip-heredoc-literals",
        "--verbose", "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_with.exitstatus).to eq(0), "stderr: #{err_with}"
      with_total = JSON.parse(out_with).dig("summary", "total")

      out_skip, err_skip, st_skip = run_hurui(
        "run", "lib/heredoc_svc.rb",
        "--enable-operators", "string_literal",
        "--skip-heredoc-literals",
        "--verbose", "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_skip.exitstatus).to eq(0), "stderr: #{err_skip}"
      skip_total = JSON.parse(out_skip).dig("summary", "total")
      expect(skip_total).to be < with_total

      out_sites, err_sites, st_sites = run_hurui(
        "run", "lib/heredoc_svc.rb",
        "--enable-operators", "string_literal",
        "--skip-heredoc-literals",
        "--skip-sites", "logging,debug_output",
        "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_sites.exitstatus).to eq(0), "stderr: #{err_sites}"
      expect(JSON.parse(out_sites).dig("summary", "total")).to eq(0)
    end
  end

  it "supports --preload and --no-preload" do
    Dir.mktmpdir do |dir|
      write_project_file(dir, "spec/spec_helper.rb", <<~RUBY)
        $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
        $hurui_default_preload = true
      RUBY
      write_project_file(dir, "spec/custom_preload.rb", <<~RUBY)
        $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
        $hurui_custom_preload = true
      RUBY
      write_project_file(dir, "lib/preload_check.rb", <<~RUBY)
        class PreloadCheck
          def inc(num)
            num + 1
          end
        end
      RUBY
      write_project_file(dir, "spec/preload_check_spec.rb", <<~RUBY)
        require "preload_check"
        RSpec.describe PreloadCheck do
          it "checks preload mode" do
            mode = ENV["EXPECT_PRELOAD_MODE"]
            expect($hurui_default_preload).to be(true) if mode == "default"
            expect($hurui_default_preload).to be_nil if mode == "none"
            expect($hurui_custom_preload).to be(true) if mode == "custom"
            expect(described_class.new.inc(4)).to eq(5)
          end
        end
      RUBY

      out_def, err_def, st_def = run_hurui(
        "run", "lib/preload_check.rb", "--format", "json", "--no-progress",
        chdir: dir, env: { "EXPECT_PRELOAD_MODE" => "default" }
      )
      expect(st_def.exitstatus).to eq(0), "stderr: #{err_def}"
      expect(JSON.parse(out_def)["baseline_failed"]).to be(false)

      out_none, err_none, st_none = run_hurui(
        "run", "lib/preload_check.rb", "--no-preload", "--format", "json", "--no-progress",
        chdir: dir, env: { "EXPECT_PRELOAD_MODE" => "none" }
      )
      expect(st_none.exitstatus).to eq(0), "stderr: #{err_none}"
      expect(JSON.parse(out_none)["baseline_failed"]).to be(false)

      out_custom, err_custom, st_custom = run_hurui(
        "run", "lib/preload_check.rb", "--preload", "spec/custom_preload.rb", "--format", "json", "--no-progress",
        chdir: dir, env: { "EXPECT_PRELOAD_MODE" => "custom" }
      )
      expect(st_custom.exitstatus).to eq(0), "stderr: #{err_custom}"
      expect(JSON.parse(out_custom)["baseline_failed"]).to be(false)
    end
  end

  it "supports --spec-dir, --spec-pattern, and --fallback-full-suite / --no-fallback-full-suite" do
    Dir.mktmpdir do |dir|
      write_project_file(dir, "spec/spec_helper.rb", "$LOAD_PATH.unshift(File.expand_path(\"../lib\", __dir__))\n")
      write_project_file(dir, "lib/unmapped_widget.rb", <<~RUBY)
        class UnmappedWidget
          def double(num)
            num * 2
          end
        end
      RUBY
      write_project_file(dir, "spec/integration/widget_flow_spec.rb", <<~RUBY)
        require_relative "../spec_helper"
        require "unmapped_widget"
        RSpec.describe UnmappedWidget do
          it "doubles values" do
            expect(described_class.new.double(4)).to eq(8)
          end
        end
      RUBY
      write_project_file(dir, "custom_specs/nested/widget_custom_spec.rb", <<~RUBY)
        require_relative "../../spec/spec_helper"
        require "unmapped_widget"
        RSpec.describe UnmappedWidget do
          it "doubles via custom spec dir" do
            expect(described_class.new.double(7)).to eq(14)
          end
        end
      RUBY

      out_no_fb, _, st_no_fb = run_hurui("run", "lib/unmapped_widget.rb", "--no-fallback-full-suite", "--format", "json", "--no-progress", chdir: dir)
      expect(st_no_fb.exitstatus).to eq(1)
      expect(JSON.parse(out_no_fb).dig("summary", "unresolved")).to be >= 1

      out_fb, err_fb, st_fb = run_hurui("run", "lib/unmapped_widget.rb", "--fallback-full-suite", "--format", "json", "--no-progress", chdir: dir)
      expect(st_fb.exitstatus).to eq(0), "stderr: #{err_fb}"
      expect(JSON.parse(out_fb).dig("summary", "killed")).to be >= 2

      out_dir, err_dir, st_dir = run_hurui("run", "lib/unmapped_widget.rb", "--spec-dir", "custom_specs", "--format", "json", "--no-progress", chdir: dir)
      expect(st_dir.exitstatus).to eq(0), "stderr: #{err_dir}"
      expect(JSON.parse(out_dir).dig("summary", "killed")).to be >= 2

      out_pat_hit, err_pat_hit, st_pat_hit = run_hurui(
        "run", "lib/unmapped_widget.rb",
        "--fallback-full-suite", "--spec-pattern", "spec/integration/*_spec.rb",
        "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_pat_hit.exitstatus).to eq(0), "stderr: #{err_pat_hit}"
      expect(JSON.parse(out_pat_hit).dig("summary", "killed")).to be >= 2

      out_pat_miss, _, st_pat_miss = run_hurui(
        "run", "lib/unmapped_widget.rb",
        "--fallback-full-suite", "--spec-pattern", "spec/nonexistent/*_spec.rb",
        "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_pat_miss.exitstatus).to eq(1)
      expect(JSON.parse(out_pat_miss).dig("summary", "unresolved")).to be >= 1
    end
  end

  it "supports --git-exclude with custom prefixes, repeatable flags, and empty override under --since" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)
      write_project_file(dir, "lib/generated/auto.rb", "class Auto; def val; 1; end; end\n")
      write_project_file(dir, "vendor/extra.rb", "class Extra; def val; 2; end; end\n")
      init_git_repo(dir)

      write_project_file(dir, "lib/calc.rb", File.read(File.join(dir, "lib/calc.rb")).sub("left + right", "left + right + 0"))
      write_project_file(dir, "lib/generated/auto.rb", "class Auto; def val; 99; end; end\n")
      write_project_file(dir, "vendor/extra.rb", "class Extra; def val; 88; end; end\n")

      out_excl, err_excl, st_excl = run_hurui(
        "run", "--since", "HEAD",
        "--git-exclude", "lib/generated/",
        "--git-exclude", "vendor/,spec/",
        "--verbose", "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_excl.exitstatus).to eq(0), "stderr: #{err_excl}\nstdout: #{out_excl}"
      data_excl = JSON.parse(out_excl)
      mutated_files = (data_excl["killed"] + data_excl["survived"] + data_excl["unresolved"]).map { |item| item["file"] }.uniq
      expect(mutated_files).to eq(["lib/calc.rb"])

      out_empty_excl, err_empty_excl, st_empty_excl = run_hurui(
        "subjects", "--since", "HEAD", "--git-exclude", "", "--format", "json",
        chdir: dir
      )
      expect(st_empty_excl.exitstatus).to eq(0), "stderr: #{err_empty_excl}"
      subj_files = JSON.parse(out_empty_excl).map { |item| item["file"] }.uniq
      expect(subj_files).to include("lib/calc.rb", "lib/generated/auto.rb", "vendor/extra.rb")
    end
  end

  it "supports --stdin for run and subjects (including line ranges) and exits 2 on empty stdin" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)

      out_run, err_run, st_run = run_hurui(
        "run", "--stdin", "--format", "json", "--no-progress",
        chdir: dir, stdin_data: "lib/calc.rb:4-6\n\n"
      )
      expect(st_run.exitstatus).to eq(0), "stderr: #{err_run}"
      data_run = JSON.parse(out_run)
      expect(data_run.dig("summary", "killed")).to be >= 4
      expect(data_run.dig("summary", "uncovered")).to eq(0)

      out_subj, err_subj, st_subj = run_hurui(
        "subjects", "--stdin", "--format", "json",
        chdir: dir, stdin_data: "lib/calc.rb:8-10\n"
      )
      expect(st_subj.exitstatus).to eq(0), "stderr: #{err_subj}"
      names = JSON.parse(out_subj).map { |entry| entry["name"] }
      expect(names).to eq(["Calc#sub"])

      _out_empty, err_empty, st_empty = run_hurui("run", "--stdin", chdir: dir, stdin_data: "\n  \n")
      expect(st_empty.exitstatus).to eq(2)
      expect(err_empty).to include("no target files specified")
    end
  end

  it "supports --target filtering and --progress / --no-progress" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)

      out_tgt, err_tgt, st_tgt = run_hurui(
        "run", "lib/calc.rb", "--target", "Calc#add", "--progress", "--verbose", "--format", "json",
        chdir: dir
      )
      expect(st_tgt.exitstatus).to eq(0), "stderr: #{err_tgt}"
      data_tgt = JSON.parse(out_tgt)
      subjects = (data_tgt["killed"] + data_tgt["survived"]).map { |item| item["subject"] }.uniq
      expect(subjects).to eq(["Calc#add"])
    end
  end

  it "catches infinite-loop mutations via --timeout 0.5 and adaptive --timeout-factor/--timeout-floor/--timeout-ceiling" do
    Dir.mktmpdir do |dir|
      create_looper_project(dir)

      out_fixed, err_fixed, st_fixed = run_hurui(
        "run", "lib/looper.rb", "--timeout", "0.5", "-j", "2", "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_fixed.exitstatus).to eq(0), "stderr: #{err_fixed}\nstdout: #{out_fixed}"
      fixed_data = JSON.parse(out_fixed)
      expect(fixed_data.dig("summary", "timeouts")).to be >= 1
      expect(fixed_data.dig("summary", "killed")).to be >= 1
      expect(fixed_data.dig("summary", "errors")).to eq(0)

      out_adapt, err_adapt, st_adapt = run_hurui(
        "run", "lib/looper.rb",
        "--timeout-factor", "0.01", "--timeout-floor", "0.3", "--timeout-ceiling", "0.4",
        "-j", "1", "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_adapt.exitstatus).to eq(0), "stderr: #{err_adapt}\nstdout: #{out_adapt}"
      adapt_data = JSON.parse(out_adapt)
      expect(adapt_data.dig("summary", "timeouts")).to be >= 1
      expect(adapt_data.dig("summary", "killed")).to be >= 1
      expect(adapt_data.dig("summary", "errors")).to eq(0)

      _out_bad, err_bad, st_bad = run_hurui("run", "lib/looper.rb", "--timeout-floor", "10", "--timeout-ceiling", "5", chdir: dir)
      expect(st_bad.exitstatus).to eq(2)
      expect(err_bad).to include("timeout_floor")

      _out_zero, err_zero, st_zero = run_hurui("run", "lib/looper.rb", "--timeout", "0", chdir: dir)
      expect(st_zero.exitstatus).to eq(2)
      expect(err_zero).to include("Invalid timeout")
    end
  end

  it "wires --sqlite-tmp-dir, --no-copy-worker-databases, and --pg-maintenance-db through DbIsolation end-to-end" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)
      write_project_file(dir, "db/test.sqlite3", "SQLITE_PLACEHOLDER")
      write_project_file(dir, "spec/sqlite_ar_preload.rb", <<~RUBY)
        $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
        module ActiveRecord
          class Base
            DbCfg = Struct.new(:configuration_hash)
            Conn = Struct.new(:log) { def execute(sql) = log << sql }
            Handler = Struct.new(:pools) do
              def clear_all_connections!(*) = nil
              def connection_pool_list(*) = pools
            end

            class << self
              attr_accessor :connected_db

              def connection_db_config
                DbCfg.new({ adapter: "sqlite3", database: "db/test.sqlite3" })
              end

              def connection_handler
                @handler ||= Handler.new([])
              end

              def connection
                @conn ||= Conn.new([])
              end

              def establish_connection(cfg)
                self.connected_db = cfg[:database]
                File.open(ENV["DB_LOG_FILE"], "a") { |io| io.puts(cfg[:database]) } if ENV["DB_LOG_FILE"]
              end
            end
          end
        end
      RUBY

      sqlite_tmp = File.join(dir, "tmp/custom_sqlite_clones")
      log_cloned = File.join(dir, "tmp/db_cloned.log")
      FileUtils.mkdir_p(File.join(dir, "tmp"))

      out_clone, err_clone, st_clone = run_hurui(
        "run", "lib/calc.rb", "--target", "Calc#add", "-j", "2",
        "--preload", "spec/sqlite_ar_preload.rb",
        "--sqlite-tmp-dir", sqlite_tmp,
        "--format", "json", "--no-progress",
        chdir: dir, env: { "DB_LOG_FILE" => log_cloned }
      )
      expect(st_clone.exitstatus).to eq(0), "stderr: #{err_clone}"
      expect(JSON.parse(out_clone).dig("summary", "killed")).to be >= 4
      cloned_entries = File.readlines(log_cloned, chomp: true)
      expect(cloned_entries).not_to be_empty
      expect(cloned_entries.all? { |entry| entry.start_with?(sqlite_tmp) }).to be(true)
      expect(Dir.glob(File.join(sqlite_tmp, "*.sqlite3"))).to be_empty

      log_nocopy = File.join(dir, "tmp/db_nocopy.log")
      out_nocopy, err_nocopy, st_nocopy = run_hurui(
        "run", "lib/calc.rb", "--target", "Calc#add", "-j", "2",
        "--preload", "spec/sqlite_ar_preload.rb",
        "--no-copy-worker-databases",
        "--format", "json", "--no-progress",
        chdir: dir, env: { "DB_LOG_FILE" => log_nocopy }
      )
      expect(st_nocopy.exitstatus).to eq(0), "stderr: #{err_nocopy}"
      expect(JSON.parse(out_nocopy).dig("summary", "killed")).to be >= 4
      expect(File.exist?(log_nocopy)).to be(false)

      write_project_file(dir, "spec/pg_ar_preload.rb", <<~RUBY)
        $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
        module ActiveRecord
          class Base
            DbCfg = Struct.new(:configuration_hash)
            Conn = Struct.new(:log) do
              def execute(sql) = log << sql
              def quote(val) = "'" + val.to_s + "'"
            end
            Handler = Struct.new(:pools) do
              def clear_all_connections!(*) = nil
              def connection_pool_list(*) = pools
            end

            class << self
              def connection_db_config
                DbCfg.new({ adapter: "postgresql", database: "app_test" })
              end

              def connection_handler
                @handler ||= Handler.new([])
              end

              def connection
                @conn ||= Conn.new([])
              end

              def establish_connection(cfg)
                File.open(ENV["PG_LOG_FILE"], "a") { |io| io.puts(cfg[:database]) } if ENV["PG_LOG_FILE"]
              end
            end
          end
        end
      RUBY

      pg_log = File.join(dir, "tmp/pg_maint.log")
      out_pg, err_pg, st_pg = run_hurui(
        "run", "lib/calc.rb", "--target", "Calc#add", "-j", "2",
        "--preload", "spec/pg_ar_preload.rb",
        "--pg-maintenance-db", "custom_maint_db",
        "--format", "json", "--no-progress",
        chdir: dir, env: { "PG_LOG_FILE" => pg_log }
      )
      expect(st_pg.exitstatus).to eq(0), "stderr: #{err_pg}"
      expect(JSON.parse(out_pg).dig("summary", "killed")).to be >= 4
      pg_dbs = File.readlines(pg_log, chomp: true)
      expect(pg_dbs).to include("custom_maint_db")
    end
  end

  it "supports `hurui operators` in text and JSON formats with --light, --quiet, and --require plugins" do
    Dir.mktmpdir do |dir|
      write_project_file(dir, "custom_op_plugin.rb", <<~RUBY)
        Hurui.register_operator(:e2e_custom_op) do |def_node, ctx|
          ctx.emit_node(def_node.body, "42", whole_body: true) if def_node.body
        end
      RUBY

      out_txt, err_txt, st_txt = run_hurui("operators", chdir: dir)
      expect(st_txt.exitstatus).to eq(0), "stderr: #{err_txt}"
      expect(out_txt).to include("comparison_operator")
      expect(out_txt).to include("[builtin]")
      expect(out_txt).to include("Total:")

      out_quiet, _, st_quiet = run_hurui("operators", "-q", chdir: dir)
      expect(st_quiet.exitstatus).to eq(0)
      expect(out_quiet).to include("comparison_operator")
      expect(out_quiet).not_to include("Total:")

      out_json, err_json, st_json = run_hurui("operators", "--require", "custom_op_plugin.rb", "--format", "json", chdir: dir)
      expect(st_json.exitstatus).to eq(0), "stderr: #{err_json}"
      entries = JSON.parse(out_json)
      custom = entries.find { |item| item["name"] == "e2e_custom_op" }
      expect(custom).not_to be_nil
      expect(custom["kind"]).to eq("custom")

      out_light, _, st_light = run_hurui("operators", "--profile", "light", "--format", "json", chdir: dir)
      expect(st_light.exitstatus).to eq(0)
      light_names = JSON.parse(out_light).map { |item| item["name"] }
      expect(light_names).to include("comparison_operator")
      expect(light_names).not_to include("call_to_nil")

      _out_bad, err_bad, st_bad = run_hurui("operators", "--format", "html", chdir: dir)
      expect(st_bad.exitstatus).to eq(2)
      expect(err_bad).to include("Unsupported format")
    end
  end

  it "supports `hurui cache clear` and `hurui cache prune` with --cache-dir and leading -c flags" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)
      cache_dir = File.join(dir, "tmp/e2e_cache")

      out_run, err_run, st_run = run_hurui(
        "run", "lib/calc.rb", "--incremental", "--cache-dir", cache_dir, "--format", "json", "--no-progress",
        chdir: dir
      )
      expect(st_run.exitstatus).to eq(0), "stderr: #{err_run}"
      expect(JSON.parse(out_run).dig("summary", "cached")).to eq(0)
      expect(Dir.glob(File.join(cache_dir, "*.json"))).not_to be_empty

      out_clear, err_clear, st_clear = run_hurui("cache", "clear", "--cache-dir", cache_dir, chdir: dir)
      expect(st_clear.exitstatus).to eq(0), "stderr: #{err_clear}"
      expect(out_clear).to include("Cleared")
      expect(Dir.glob(File.join(cache_dir, "*.json"))).to be_empty

      yaml_cache = File.join(dir, "tmp/leading_cfg_cache")
      FileUtils.mkdir_p(yaml_cache)
      3.times do |idx|
        entry = File.join(yaml_cache, "item_#{idx}.json")
        File.write(entry, "{}")
        File.utime(Time.now - (60 - idx), Time.now - (60 - idx), entry)
      end
      write_project_file(dir, "custom_cache.yml", "cache_dir: #{yaml_cache}\n")

      out_prune, err_prune, st_prune = run_hurui("--config=custom_cache.yml", "cache", "prune", "--max-entries", "1", chdir: dir)
      expect(st_prune.exitstatus).to eq(0), "stderr: #{err_prune}"
      expect(out_prune).to include("Pruned 2 cached file(s)")
      expect(Dir.glob(File.join(yaml_cache, "*.json")).length).to eq(1)

      out_lead_clear, err_lead_clear, st_lead_clear = run_hurui("-c", "custom_cache.yml", "cache", "clear", chdir: dir)
      expect(st_lead_clear.exitstatus).to eq(0), "stderr: #{err_lead_clear}"
      expect(out_lead_clear).to include("Cleared 1 cached file(s)")

      _out_unknown, err_unknown, st_unknown = run_hurui("cache", "destroy", chdir: dir)
      expect(st_unknown.exitstatus).to eq(2)
      expect(err_unknown).to include("unknown cache subcommand")

      out_missing, _, st_missing = run_hurui("cache", chdir: dir)
      expect(st_missing.exitstatus).to eq(2)
      expect(out_missing).to include("Usage: hurui cache")
    end
  end

  it "supports --require plugins, multi-format --format outputs, and --format github annotations" do
    Dir.mktmpdir do |dir|
      create_calc_project(dir)
      write_project_file(dir, "my_plugin.rb", <<~RUBY)
        class MiniReporter < Hurui::Reporter::Base
          def structured? = true

          def render(report, io: nil)
            _ = io
            "MINI total=\#{report.total} killed=\#{report.killed} uncovered=\#{report.uncovered}\\n"
          end
        end

        Hurui.register_reporter(:mini_summary, MiniReporter)
        Hurui.register_operator(:mini_zero) do |def_node, ctx|
          ctx.emit_node(def_node.body, "0", whole_body: true) if def_node.body
        end
      RUBY

      out_multi, err_multi, st_multi = run_hurui(
        "-r", "my_plugin.rb",
        "run", "lib/calc.rb",
        "-f", "text",
        "-f", "json:tmp/out.json",
        "-f", "html:tmp/out.html",
        "-f", "github:tmp/out.gh",
        "-f", "mini_summary:tmp/out.mini",
        "--no-color", "--no-progress",
        chdir: dir
      )
      expect(st_multi.exitstatus).to eq(0), "stderr: #{err_multi}\nstdout: #{out_multi}"
      expect(out_multi).to include("Hurui v#{Hurui::VERSION}")
      expect(JSON.parse(File.read(File.join(dir, "tmp/out.json"))).dig("summary", "killed")).to be >= 8
      expect(File.read(File.join(dir, "tmp/out.html"))).to include("<!DOCTYPE html>")
      gh_text = File.read(File.join(dir, "tmp/out.gh"))
      expect(gh_text).to include("::warning ")
      expect(gh_text).to include("::notice title=Hurui Mutation Report::")
      expect(File.read(File.join(dir, "tmp/out.mini"))).to match(/MINI total=\d+ killed=\d+ uncovered=\d+/)

      _out_conflict, err_conflict, st_conflict = run_hurui(
        "run", "lib/calc.rb", "-f", "text", "-f", "json", "--output", "tmp/conflict.txt",
        chdir: dir
      )
      expect(st_conflict.exitstatus).to eq(2)
      expect(err_conflict).to include("Cannot combine --output")

      _out_missing_req, err_missing_req, st_missing_req = run_hurui(
        "run", "lib/calc.rb", "--require", "nonexistent_hurui_plugin_xyz",
        chdir: dir
      )
      expect(st_missing_req.exitstatus).to eq(2)
      expect(err_missing_req).to include("Failed to require plugin")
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

  it "handles all subcommands and error/boundary exit codes cleanly via exe/hurui" do
    Dir.mktmpdir do |dir|
      out_ver, _, st_ver = run_hurui("version", chdir: dir)
      expect(st_ver.exitstatus).to eq(0)
      expect(out_ver).to include("hurui #{Hurui::VERSION}")

      %w[run subjects operators init cache].each do |subcmd|
        out_help, _, st_help = run_hurui("help", subcmd, chdir: dir)
        expect(st_help.exitstatus).to eq(0)
        expect(out_help).to include("Usage: hurui")
      end

      out_init, _, st_init = run_hurui("init", "-o", "config/custom.yml", chdir: dir)
      expect(st_init.exitstatus).to eq(0)
      expect(out_init).to include("Created config/custom.yml")
      expect(File.exist?(File.join(dir, "config/custom.yml"))).to be(true)

      _out_no_tgt, err_no_tgt, st_no_tgt = run_hurui("run", chdir: dir)
      expect(st_no_tgt.exitstatus).to eq(2)
      expect(err_no_tgt).to include("no target files specified")

      _out_missing, err_missing, st_missing = run_hurui("run", "lib/missing.rb", chdir: dir)
      expect(st_missing.exitstatus).to eq(2)
      expect(err_missing).to include("Target file not found")

      _out_unknown, err_unknown, st_unknown = run_hurui("run", "--totally-invalid-option", chdir: dir)
      expect(st_unknown.exitstatus).to eq(2)
      expect(err_unknown).to include("invalid option")

      _out_score, err_score, st_score = run_hurui("run", "--min-score", "1.5", "lib/missing.rb", chdir: dir)
      expect(st_score.exitstatus).to eq(2)
      expect(err_score).to include("between 0.0 and 1.0")

      empty_dir = File.join(dir, "empty_src")
      FileUtils.mkdir_p(empty_dir)
      out_empty, err_empty, st_empty = run_hurui("run", "empty_src", "--format", "json", "--no-progress", chdir: dir)
      expect(st_empty.exitstatus).to eq(0), "stderr: #{err_empty}"
      expect(JSON.parse(out_empty).dig("summary", "total")).to eq(0)

      write_project_file(dir, "lib/clean.rb", "class Clean; def ok; true; end; end\n")
      init_git_repo(dir)
      out_since_zero, err_since_zero, st_since_zero = run_hurui("run", "--since", "HEAD", "--format", "json", "--no-progress", chdir: dir)
      expect(st_since_zero.exitstatus).to eq(0), "stderr: #{err_since_zero}"
      expect(JSON.parse(out_since_zero).dig("summary", "total")).to eq(0)
    end
  end
end
