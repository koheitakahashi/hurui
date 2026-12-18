# frozen_string_literal: true

require "spec_helper"
require "fileutils"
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
        expect(described_class.new(["init"], stdout: out2, stderr: err2).run).to eq(1)
        expect(err2.string).to include("already exists")

        out_force = StringIO.new
        expect(described_class.new(["init", "--force"], stdout: out_force).run).to eq(0)
        expect(out_force.string).to include("Created .hurui.yml")

        out_custom = StringIO.new
        expect(described_class.new(["init", "--output", "config/hurui.yml"], stdout: out_custom).run).to eq(0)
        expect(File.exist?("config/hurui.yml")).to be(true)
      end
    end
  end

  it "clears cached verdict files via `hurui cache clear`" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p(".hurui/cache")
        File.write(".hurui/cache/abc.json", "{}")
        out = StringIO.new
        expect(described_class.new(%w[cache clear], stdout: out).run).to eq(0)
        expect(out.string).to include("Cleared 1 cached file(s)")
        expect(Dir.glob(".hurui/cache/*.json")).to be_empty
      end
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
end
