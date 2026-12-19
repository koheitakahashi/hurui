# frozen_string_literal: true

require "prism"
require "spec_helper"
require "hurui/rake_task"

RSpec.describe "Sorbet RBI definitions (rbi/hurui.rbi)" do
  let(:repo_root) { File.expand_path("../..", __dir__) }
  let(:rbi_path) { File.join(repo_root, "rbi", "hurui.rbi") }
  let(:rbi_source) { File.read(rbi_path) }

  it "exists, uses typed: strong, and parses cleanly with Prism" do
    expect(File.file?(rbi_path)).to be(true)
    expect(rbi_source.lines.first.to_s.strip).to eq("# typed: strong")
    expect(Prism.parse_success?(rbi_source)).to be(true)
  end

  it "declares real public Hurui constants, singleton methods, and nested namespaces" do
    declared_singleton_methods = rbi_source.scan(/^\s{2}def self\.(\w+[?!]?)/).flatten
    expect(declared_singleton_methods).not_to be_empty
    declared_singleton_methods.each do |method_name|
      expect(Hurui).to respond_to(method_name.to_sym)
    end

    declared_top_classes = rbi_source.scan(/^\s{2}(?:class|module)\s+([A-Z]\w*)/).flatten
    expect(declared_top_classes).to include(
      "Config", "ConfigLoader", "PluginLoader", "TargetResolver",
      "RunReport", "Mutation", "MutationResult", "Subject", "Mutator",
      "Runner", "CLI", "Cache", "RakeTask", "Railtie", "Integration", "Reporter", "Error"
    )
    declared_top_classes.reject { |const_name| const_name == "Railtie" }.each do |const_name|
      expect(Hurui.const_defined?(const_name.to_sym)).to be(true)
    end

    %w[OutputTarget Mutation Specs Reporting Timeout Database Cache].each do |section_name|
      expect(Hurui::Config.const_defined?(section_name.to_sym)).to be(true)
    end
    %w[Registry MutationOutcome Base Rspec].each do |integration_const|
      expect(Hurui::Integration.const_defined?(integration_const.to_sym)).to be(true)
    end
    %w[Registry Base Text Json Html Github].each do |reporter_const|
      expect(Hurui::Reporter.const_defined?(reporter_const.to_sym)).to be(true)
    end
  end

  it "includes rbi/hurui.rbi in hurui.gemspec spec.files" do
    gemspec = Gem::Specification.load(File.join(repo_root, "hurui.gemspec"))
    expect(gemspec.files).to include("rbi/hurui.rbi")
  end
end
