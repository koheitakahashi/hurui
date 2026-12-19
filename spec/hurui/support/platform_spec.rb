# frozen_string_literal: true

require "spec_helper"

RSpec.describe Hurui::Support::Platform do
  describe ".default_jobs" do
    it "returns detected CPU cores when within DEFAULT_MAX_AUTO_JOBS on non-darwin platforms" do
      stub_const("RUBY_PLATFORM", "x86_64-linux")
      allow(Etc).to receive(:nprocessors).and_return(4)

      expect(described_class.default_jobs).to eq(4)
    end

    it "caps detected CPU cores at DEFAULT_MAX_AUTO_JOBS on many-core Linux or container hosts" do
      stub_const("RUBY_PLATFORM", "x86_64-linux")
      allow(Etc).to receive(:nprocessors).and_return(32)

      expect(described_class.default_jobs).to eq(described_class::DEFAULT_MAX_AUTO_JOBS)
    end

    it "uses darwin performance cores and caps them at DEFAULT_MAX_AUTO_JOBS" do
      stub_const("RUBY_PLATFORM", "arm64-darwin24")
      allow(described_class).to receive(:darwin_perf_cores).and_return(12)

      expect(described_class.default_jobs).to eq(described_class::DEFAULT_MAX_AUTO_JOBS)

      allow(described_class).to receive(:darwin_perf_cores).and_return(6)
      expect(described_class.default_jobs).to eq(6)
    end

    it "falls back to capped Etc.nprocessors when darwin performance cores cannot be detected" do
      stub_const("RUBY_PLATFORM", "arm64-darwin24")
      allow(described_class).to receive(:darwin_perf_cores).and_return(nil)
      allow(Etc).to receive(:nprocessors).and_return(16)

      expect(described_class.default_jobs).to eq(described_class::DEFAULT_MAX_AUTO_JOBS)
    end

    it "never returns less than 1 worker" do
      stub_const("RUBY_PLATFORM", "x86_64-linux")
      allow(Etc).to receive(:nprocessors).and_return(0)

      expect(described_class.default_jobs).to eq(1)
    end
  end
end
