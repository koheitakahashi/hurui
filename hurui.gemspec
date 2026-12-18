# frozen_string_literal: true

require_relative "lib/hurui/version"

Gem::Specification.new do |spec|
  spec.name = "hurui"
  spec.version = Hurui::VERSION
  spec.authors = ["Kohei Takahashi"]
  spec.email = ["426koohei@gmail.com"]
  spec.license = "MIT"

  spec.summary = "Fast, Pure-Ruby mutation testing & low-ROI test sifter powered by Prism and Mutant Schemata"
  spec.description = <<~DESC.tr("\n", " ").strip
    Hurui (ふるい = sieve) is a clean-slate, Pure-Ruby mutation testing and test-ROI auditing gem for Ruby & Rails.
    It combines Prism AST mutation generation, statement-level Mutant Schemata (zero-eval switching),
    official Example#run in-memory RSpec replay, persistent multi-core Zygote workers, and kill-matrix
    redundancy auditing to sift strong tests from weak, redundant, or slow ones.
  DESC
  spec.homepage = "https://github.com/koheitakahashi/hurui"
  spec.required_ruby_version = ">= 3.3.0"

  spec.metadata = {
    "homepage_uri" => spec.homepage,
    "source_code_uri" => spec.homepage,
    "bug_tracker_uri" => "#{spec.homepage}/issues"
  }

  spec.files = Dir.glob("{lib,exe}/**/*").select { |f| File.file?(f) } +
               %w[LICENSE.txt README.md].select { |f| File.file?(f) }
  spec.bindir = "exe"
  spec.executables = ["hurui"]
  spec.require_paths = ["lib"]

  spec.add_dependency "prism", ">= 1.0", "< 3"
end
