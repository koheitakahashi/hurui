# frozen_string_literal: true

require "spec_helper"
require "stringio"

RSpec.describe Hurui::Integration::Rspec do
  after { described_class.reset_version_warnings! }

  describe "#check_rspec_version!" do
    it "warns once per unsupported version including pre-releases, stays silent on supported or invalid versions" do
      err_io = StringIO.new
      logger = Hurui::Support::Logger.new(io: err_io)
      runner = described_class.new(Hurui::Config.new, logger: logger)

      %w[3.11.0 4.0.0 4.0.0.pre 4.0.0.rc1].each do |ver|
        err_io.truncate(0)
        err_io.rewind
        stub_const("RSpec::Core::Version::STRING", ver)
        runner.send(:check_rspec_version!)
        expect(err_io.string).to include("Untested rspec-core version #{ver}")

        err_io.truncate(0)
        err_io.rewind
        runner.send(:check_rspec_version!)
        expect(err_io.string).to eq("")
      end

      %w[3.12.0 3.13.2 not-a-version].each do |ver|
        err_io.truncate(0)
        err_io.rewind
        stub_const("RSpec::Core::Version::STRING", ver)
        runner.send(:check_rspec_version!)
        expect(err_io.string).to eq("")
      end
    end
  end
end
