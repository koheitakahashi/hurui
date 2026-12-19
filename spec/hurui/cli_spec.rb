# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"

RSpec.describe Hurui::CLI do
  it "prints version and help and returns 0 without calling Kernel#exit" do
    %w[version --version -V].each do |arg|
      out = StringIO.new
      expect(described_class.new([arg], stdout: out).run).to eq(0)
      expect(out.string).to include("hurui #{Hurui::VERSION}")
    end

    out_sub = StringIO.new
    expect(described_class.new(["run", "--version"], stdout: out_sub).run).to eq(0)
    expect(out_sub.string).to include("hurui #{Hurui::VERSION}")

    %w[help --help -h].each do |arg|
      out_h = StringIO.new
      expect(described_class.new([arg], stdout: out_h).run).to eq(0)
      expect(out_h.string).to include("Usage: hurui")
    end

    out_rh = StringIO.new
    expect(described_class.new(["run", "--help"], stdout: out_rh).run).to eq(0)
    expect(out_rh.string).to include("Options:")
  end

  it "creates .hurui.yml on `init`, supports --help, --force, and --output" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        out_help = StringIO.new
        expect(described_class.new(["init", "--help"], stdout: out_help).run).to eq(0)
        expect(out_help.string).to include("Usage: hurui init")
        expect(File.exist?(".hurui.yml")).to be(false)

        out = StringIO.new
        err = StringIO.new
        expect(described_class.new(["init"], stdout: out, stderr: err).run).to eq(0)
        expect(File.exist?(".hurui.yml")).to be(true)
        expect(out.string).to include("Created .hurui.yml")

        out2 = StringIO.new
        err2 = StringIO.new
        expect(described_class.new(["init"], stdout: out2, stderr: err2).run).to eq(2)
        expect(err2.string).to include("already exists")

        out_extra = StringIO.new
        err_extra = StringIO.new
        expect(described_class.new(%w[init unexpected_arg], stdout: out_extra, stderr: err_extra).run).to eq(2)
        expect(err_extra.string).to include("unexpected argument")

        out_force = StringIO.new
        expect(described_class.new(["init", "--force"], stdout: out_force).run).to eq(0)
        expect(out_force.string).to include("Created .hurui.yml")

        out_custom = StringIO.new
        expect(described_class.new(["init", "--output", "config/hurui.yml"], stdout: out_custom).run).to eq(0)
        expect(File.exist?("config/hurui.yml")).to be(true)
      end
    end
  end

  it "clears cached verdict files via `hurui cache clear` with default, --cache-dir, and -c options" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p(".hurui/cache")
        File.write(".hurui/cache/abc.json", "{}")
        out = StringIO.new
        expect(described_class.new(%w[cache clear], stdout: out).run).to eq(0)
        expect(out.string).to include("Cleared 1 cached file(s)")
        expect(Dir.glob(".hurui/cache/*.json")).to be_empty

        FileUtils.mkdir_p("tmp/custom_cache")
        File.write("tmp/custom_cache/def.json", "{}")
        out_dir = StringIO.new
        expect(described_class.new(%w[cache clear --cache-dir tmp/custom_cache], stdout: out_dir).run).to eq(0)
        expect(out_dir.string).to include("Cleared 1 cached file(s) from tmp/custom_cache")
        expect(Dir.glob("tmp/custom_cache/*.json")).to be_empty

        FileUtils.mkdir_p("tmp/yaml_cache")
        File.write("tmp/yaml_cache/ghi.json", "{}")
        File.write("custom.yml", "cache:\n  dir: tmp/yaml_cache\n")
        out_cfg = StringIO.new
        expect(described_class.new(%w[cache clear -c custom.yml], stdout: out_cfg).run).to eq(0)
        expect(out_cfg.string).to include("Cleared 1 cached file(s) from tmp/yaml_cache")
        expect(Dir.glob("tmp/yaml_cache/*.json")).to be_empty

        FileUtils.mkdir_p("tmp/prune_cache")
        3.times do |idx|
          path = "tmp/prune_cache/entry_#{idx}.json"
          File.write(path, "{}")
          File.utime(Time.now - (100 - idx), Time.now - (100 - idx), path)
        end
        out_prune = StringIO.new
        expect(described_class.new(%w[cache prune --cache-dir tmp/prune_cache --max-entries 1], stdout: out_prune).run).to eq(0)
        expect(out_prune.string).to include("Pruned 2 cached file(s)")
        expect(Dir.glob("tmp/prune_cache/*.json")).to eq(["tmp/prune_cache/entry_2.json"])

        err_prune_zero = StringIO.new
        expect(described_class.new(%w[cache prune --cache-dir tmp/prune_cache --max-entries 0], stderr: err_prune_zero).run).to eq(2)
        expect(err_prune_zero.string).to include("Invalid max_entries")
      end
    end
  end

  it "exits 0 with an empty report when --since or --exclude matches zero target files" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("lib")
        File.write("lib/sample.rb", "class Sample; def val; 1; end; end\n")
        system("git", "init", "-q")
        system("git", "add", ".")
        system("git", "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "init")

        out_since = StringIO.new
        err_since = StringIO.new
        expect(described_class.new(%w[run --since HEAD --no-progress], stdout: out_since, stderr: err_since).run).to eq(0)
        expect(out_since.string).to include("PASS")

        out_excl = StringIO.new
        err_excl = StringIO.new
        expect(described_class.new(%w[run lib/sample.rb --exclude lib/** --no-progress], stdout: out_excl, stderr: err_excl).run).to eq(0)
        expect(out_excl.string).to include("PASS")
      end
    end
  end

  it "validates targets, line ranges, and format in `hurui subjects`" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("lib")
        File.write("lib/demo.rb", <<~RUBY)
          class Demo
            def first_method
              1 + 1
            end

            def second_method
              2 + 2
            end
          end
        RUBY

        out_range = StringIO.new
        expect(described_class.new(%w[subjects lib/demo.rb:6-8], stdout: out_range).run).to eq(0)
        expect(out_range.string).to include("Demo#second_method")
        expect(out_range.string).not_to include("Demo#first_method")

        err_missing = StringIO.new
        expect(described_class.new(%w[subjects lib/missing.rb], stderr: err_missing).run).to eq(2)
        expect(err_missing.string).to include("Target file not found")

        err_fmt = StringIO.new
        expect(described_class.new(%w[subjects --format html lib/demo.rb], stderr: err_fmt).run).to eq(2)
        expect(err_fmt.string).to include("Unsupported format")
      end
    end
  end

  it "resolves --output relative to configured root" do
    Dir.mktmpdir do |dir|
      sub = File.join(dir, "app_root")
      FileUtils.mkdir_p(File.join(sub, "lib"))
      File.write(File.join(sub, "lib/empty.rb"), "class Empty; end\n")
      yaml_path = File.join(dir, "hurui.yml")
      File.write(yaml_path, "root: #{sub}\n")

      out = StringIO.new
      expect(described_class.new(["run", "-c", yaml_path, "lib/empty.rb", "--format", "json", "--output", "tmp/out.json", "--no-progress"], stdout: out).run).to eq(0)
      expect(File.exist?(File.join(sub, "tmp/out.json"))).to be(true)
    end
  end

  it "returns exit code 2 for missing target files, invalid flags, or invalid format" do
    err1 = StringIO.new
    expect(described_class.new(["run"], stderr: err1).run).to eq(2)
    expect(err1.string).to include("no target files specified")

    err2 = StringIO.new
    expect(described_class.new(["run", "--definitely-unknown-flag"], stderr: err2).run).to eq(2)
    expect(err2.string).to include("invalid option")

    err3 = StringIO.new
    expect(described_class.new(["run", "--format", "yaml", "lib/hurui.rb"], stderr: err3).run).to eq(2)
    expect(err3.string).to include("Invalid format")

    err4 = StringIO.new
    expect(described_class.new(["run", "--config", "nonexistent_hurui.yml", "lib/hurui.rb"], stderr: err4).run).to eq(2)
    expect(err4.string).to include("Config file not found")
  end

  it "lists operators via `hurui operators`, supports `hurui help <subcmd>`, leading flags, and command typo hints" do
    out_ops = StringIO.new
    expect(described_class.new(%w[operators --format json], stdout: out_ops).run).to eq(0)
    parsed_ops = JSON.parse(out_ops.string)
    expect(parsed_ops.map { |entry| entry["name"] }).to include("comparison_operator", "call_to_nil")

    out_light = StringIO.new
    expect(described_class.new(%w[operators --light --format json], stdout: out_light).run).to eq(0)
    light_names = JSON.parse(out_light.string).map { |entry| entry["name"] }
    expect(light_names).to include("comparison_operator")
    expect(light_names).not_to include("call_to_nil")

    out_help_init = StringIO.new
    expect(described_class.new(%w[help init], stdout: out_help_init).run).to eq(0)
    expect(out_help_init.string).to include("Usage: hurui init")

    out_help_ops = StringIO.new
    expect(described_class.new(%w[help operators], stdout: out_help_ops).run).to eq(0)
    expect(out_help_ops.string).to include("Usage: hurui operators")

    err_typo = StringIO.new
    expect(described_class.new(%w[rnu lib/hurui.rb], stderr: err_typo).run).to eq(2)
    expect(err_typo.string).to include("did you mean command 'run'?")
  end

  it "supports multi-format reporting via repeatable -f FMT[:FILE]" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("lib")
        File.write("lib/empty.rb", "class Empty; end\n")

        out = StringIO.new
        status = described_class.new(
          %w[run lib/empty.rb -f text -f json:tmp/report.json -f html:tmp/report.html --no-progress],
          stdout: out
        ).run
        expect(status).to eq(0)
        expect(out.string).to include("Hurui v#{Hurui::VERSION}")
        expect(out.string).to include("Wrote json report to tmp/report.json")
        expect(File.exist?("tmp/report.json")).to be(true)
        expect(File.exist?("tmp/report.html")).to be(true)

        out_json = StringIO.new
        err_json = StringIO.new
        st_json = described_class.new(
          %w[run lib/empty.rb -f json -f html:tmp/report2.html --no-progress],
          stdout: out_json,
          stderr: err_json
        ).run
        expect(st_json).to eq(0)
        expect { JSON.parse(out_json.string) }.not_to raise_error
        expect(err_json.string).to include("Wrote html report to tmp/report2.html")

        File.write(".hurui.yml", "reporting:\n  format:\n    - html:tmp/from_yaml.html\n")
        out_ops_yml = StringIO.new
        expect(described_class.new(%w[operators --format json], stdout: out_ops_yml).run).to eq(0)
        expect { JSON.parse(out_ops_yml.string) }.not_to raise_error

        out_subj_file = StringIO.new
        expect(described_class.new(%w[subjects -f json:tmp/subjects.json lib/empty.rb], stdout: out_subj_file).run).to eq(0)
        expect(File.exist?("tmp/subjects.json")).to be(true)

        out_help_leading = StringIO.new
        expect(described_class.new(%w[-c .hurui.yml help init], stdout: out_help_leading).run).to eq(0)
        expect(out_help_leading.string).to include("Usage: hurui init")
      end
    end
  end

  it "handles leading flags before cache subcommand, YAML html format for subjects/operators, and extra args" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("lib")
        File.write("lib/demo.rb", "class Demo\n  def add(val)\n    val + 1\n  end\nend\n")
        FileUtils.mkdir_p("tmp/yaml_cache")
        File.write("tmp/yaml_cache/entry.json", "{}")
        File.write(".hurui.yml", "reporting:\n  format: html:report.html\ncache:\n  dir: tmp/yaml_cache\n")

        out_ops = StringIO.new
        expect(described_class.new(%w[operators], stdout: out_ops).run).to eq(0)
        expect(out_ops.string).to include("comparison_operator")

        out_subj = StringIO.new
        expect(described_class.new(%w[subjects lib/demo.rb], stdout: out_subj).run).to eq(0)
        expect(out_subj.string).to include("Demo#add")
        expect(File.exist?("report.html")).to be(false)

        out_subj_inline = StringIO.new
        expect(described_class.new(%w[subjects -f json:out.json lib/demo.rb], stdout: out_subj_inline).run).to eq(0)
        expect(File.exist?("out.json")).to be(true)
        expect(File.exist?("report.html")).to be(false)

        out_subj_multi = StringIO.new
        expect(described_class.new(%w[subjects -f text -f json:out2.json lib/demo.rb], stdout: out_subj_multi).run).to eq(0)
        expect(File.exist?("out2.json")).to be(true)

        out_help_h = StringIO.new
        expect(described_class.new(%w[help --help], stdout: out_help_h).run).to eq(0)
        expect(out_help_h.string).to include("Usage: hurui")

        out_ver_h = StringIO.new
        expect(described_class.new(%w[version --help], stdout: out_ver_h).run).to eq(0)
        expect(out_ver_h.string).to include("Usage: hurui version")

        out_subj_help = StringIO.new
        expect(described_class.new(%w[subjects --help], stdout: out_subj_help).run).to eq(0)
        expect(out_subj_help.string).to include("Usage: hurui subjects")
        expect(out_subj_help.string).not_to include("--copy-worker-databases")

        out_cache = StringIO.new
        expect(described_class.new(%w[-c .hurui.yml cache clear], stdout: out_cache).run).to eq(0)
        expect(out_cache.string).to include("Cleared 1 cached file(s)")

        out_no_cfg = StringIO.new
        expect(described_class.new(%w[--no-config operators], stdout: out_no_cfg).run).to eq(0)
        expect(out_no_cfg.string).to include("comparison_operator")

        err_ops_extra = StringIO.new
        expect(described_class.new(%w[operators extra], stderr: err_ops_extra).run).to eq(2)
        expect(err_ops_extra.string).to include("unexpected argument")

        err_cache_extra = StringIO.new
        expect(described_class.new(%w[cache clear extra], stderr: err_cache_extra).run).to eq(2)
        expect(err_cache_extra.string).to include("unexpected argument")

        err_help_unknown = StringIO.new
        expect(described_class.new(%w[help unknown_cmd], stderr: err_help_unknown).run).to eq(2)
        expect(err_help_unknown.string).to include("unknown command")

        err_ver_extra = StringIO.new
        expect(described_class.new(%w[version extra], stderr: err_ver_extra).run).to eq(2)
        expect(err_ver_extra.string).to include("unexpected argument")

        cli_bt = described_class.new(%w[--no-config --baseline-timeout 450 lib/sample.rb])
        parsed_cfg, = cli_bt.send(:parse_run_config, banner: "Usage: hurui")
        expect(parsed_cfg.timeout.baseline_seconds).to eq(450.0)
        expect(parsed_cfg.effective_baseline_timeout).to eq(450.0)
      end
    end
  end
end
