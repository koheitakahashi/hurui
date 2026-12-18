# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "tmpdir"

RSpec.describe Hurui::CLI do
  it "prints version and exits 0 for `version` and `--version`" do
    out = StringIO.new
    expect(described_class.new(["version"], stdout: out).run).to eq(0)
    expect(out.string).to include("hurui #{Hurui::VERSION}")

    out2 = StringIO.new
    expect(described_class.new(["--version"], stdout: out2).run).to eq(0)
    expect(out2.string).to include("hurui #{Hurui::VERSION}")

    out3 = StringIO.new
    expect(described_class.new(["run", "--help"], stdout: out3).run).to eq(0)
    expect(out3.string).to include("Usage: hurui")
  end

  it "creates .hurui.yml on `init`, handles `init --help` without creating a file, and returns 1 if it already exists" do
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
