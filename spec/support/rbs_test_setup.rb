# frozen_string_literal: true

require "optparse"
require "shellwords"
require "rbs/cli"
require "rbs/test/setup"
require "hurui"

# `rbs/test/setup` installs hooks via `TracePoint.trace(:end)`, which does not fire for
# `Const = Data.define(...)` classes. Explicitly install RBS runtime type-checking hooks
# on every public `Data.define` class declared in `sig/hurui.rbs`.
module HuruiRbsDataDefineSetup
  DATA_DEFINE_CLASSES = [
    Hurui::TargetResolver::Result,
    Hurui::Config::OutputTarget,
    Hurui::Config::Mutation,
    Hurui::Config::Specs,
    Hurui::Config::Reporting,
    Hurui::Config::Timeout,
    Hurui::Config::Database,
    Hurui::Config::Cache,
    Hurui::Subject,
    Hurui::Mutator::Operators::OperatorSpec,
    Hurui::Mutation,
    Hurui::MutationResult,
    Hurui::Integration::MutationOutcome
  ].freeze

  module_function

  def install!
    options = RBS::CLI::LibraryOptions.new
    OptionParser.new { |parser| options.setup_library_options(parser) }.parse!(Shellwords.shellsplit(ENV["RBS_TEST_OPT"] || "-I sig"))
    env = RBS::Environment.from_loader(options.loader).resolve_type_names
    tester = RBS::Test::Tester.new(env: env)

    helper = Object.new.extend(RBS::Test::SetupHelper)
    sample_size = helper.get_sample_size(ENV["RBS_TEST_SAMPLE_SIZE"] || "")
    double_classes = helper.to_double_class(ENV.fetch("RBS_TEST_DOUBLE_SUITE", nil))
    unchecked = (ENV["RBS_TEST_UNCHECKED_CLASSES"] || "").split(",").map(&:strip).push(*double_classes)

    RBS::Test::Hook.guard do
      DATA_DEFINE_CLASSES.each do |klass|
        tester.install!(klass, sample_size: sample_size, unchecked_classes: unchecked)
      end
    end
  end
end

HuruiRbsDataDefineSetup.install!
