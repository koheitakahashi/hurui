# frozen_string_literal: true

require "prism"
require "spec_helper"
require "hurui/rake_task"

RSpec.describe "Sorbet RBI definitions (rbi/hurui.rbi)" do
  let(:repo_root) { File.expand_path("..", __dir__) }
  let(:rbi_path) { File.join(repo_root, "rbi", "hurui.rbi") }
  let(:rbi_source) { File.read(rbi_path) }

  it "exists, uses typed: strong, and parses cleanly with Prism" do
    expect(File.file?(rbi_path)).to be(true)
    expect(rbi_source.lines.first.to_s.strip).to eq("# typed: strong")
    expect(Prism.parse_success?(rbi_source)).to be(true)
  end

  it "declares real public Hurui constants and singleton methods" do
    declared_singleton_methods = rbi_source.scan(/^\s{2}def self\.(\w+[?!]?)/).flatten
    expect(declared_singleton_methods).not_to be_empty
    declared_singleton_methods.each do |method_name|
      expect(Hurui).to respond_to(method_name.to_sym)
    end

    declared_top_classes = rbi_source.scan(/^\s{2}(?:class|module)\s+([A-Z]\w*)/).flatten
    expect(declared_top_classes).to include("Config", "RunReport", "Mutation", "MutationResult", "Subject", "CLI", "RakeTask", "Error")
    declared_top_classes.each do |const_name|
      expect(Hurui.const_defined?(const_name.to_sym)).to be(true)
    end
  end

  it "includes rbi/hurui.rbi in hurui.gemspec spec.files" do
    gemspec = Gem::Specification.load(File.join(repo_root, "hurui.gemspec"))
    expect(gemspec.files).to include("rbi/hurui.rbi")
  end
end
