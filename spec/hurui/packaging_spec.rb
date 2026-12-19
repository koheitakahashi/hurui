# frozen_string_literal: true

require "spec_helper"

RSpec.describe "hurui.gemspec packaging" do
  let(:repo_root) { File.expand_path("../..", __dir__) }
  let(:gemspec) { Gem::Specification.load(File.join(repo_root, "hurui.gemspec")) }

  it "includes all runtime lib files, HTML ERB templates, executable, RBS signatures, and release docs" do
    expect(gemspec).not_to be_nil
    expect(gemspec.executables).to eq(["hurui"])
    expect(gemspec.files).to include(
      "lib/hurui.rb",
      "lib/hurui/railtie.rb",
      "lib/hurui/rake_task.rb",
      "lib/hurui/reporter/templates/report.html.erb",
      "lib/hurui/reporter/templates/baseline_failure.html.erb",
      "exe/hurui",
      "sig/hurui.rbs",
      "rbi/hurui.rbi",
      "LICENSE.txt",
      "README.md",
      "CHANGELOG.md"
    )
    expect(gemspec.files.none? { |path| path.start_with?("spec/") }).to be(true)
    expect(gemspec.dependencies.select { |dep| dep.type == :runtime }.map(&:name)).to eq(["prism"])
  end
end
