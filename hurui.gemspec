# frozen_string_literal: true

require_relative "lib/hurui/version"

Gem::Specification.new do |spec|
  spec.name = "hurui"
  spec.version = Hurui::VERSION
  spec.authors = ["Kohei Takahashi"]
  spec.email = ["426koohei@gmail.com"]
  spec.license = "MIT"

  spec.summary = "Fast, Pure-Ruby mutation testing for Ruby & Rails (RSpec), powered by Prism and Mutant Schemata"
  spec.description = <<~DESC.tr("\n", " ").strip
    Hurui (ふるい = sieve) is a clean-slate, Pure-Ruby, zero-native-extension mutation testing gem for Ruby & Rails (RSpec).
    It combines Prism AST mutation generation, statement-level Mutant Schemata (nanosecond mutation switching),
    official Example#run in-memory RSpec replay, persistent multi-core Zygote workers with automatic SQLite/PostgreSQL/MySQL
    worker database isolation, and first-class Sorbet (sorbet-runtime) compatibility.
  DESC
  spec.homepage = "https://github.com/koheitakahashi/hurui"
  spec.required_ruby_version = ">= 3.3.0"

  spec.metadata = {
    "source_code_uri" => spec.homepage,
    "bug_tracker_uri" => "#{spec.homepage}/issues",
    "changelog_uri" => "#{spec.homepage}/blob/main/CHANGELOG.md",
    "rubygems_mfa_required" => "true"
  }

  spec.files = Dir.glob("{lib,exe}/**/*").select { |path| File.file?(path) } +
               %w[LICENSE.txt README.md CHANGELOG.md].select { |path| File.file?(path) }
  spec.bindir = "exe"
  spec.executables = ["hurui"]
  spec.require_paths = ["lib"]

  spec.add_dependency "prism", ">= 1.0", "< 3"
end
