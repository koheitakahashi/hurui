# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Hurui::PluginLoader do
  it "requires local plugin files relative to root and raises ConfigurationError on missing plugins" do
    Dir.mktmpdir do |dir|
      marker = File.join(dir, "loaded.txt")
      File.write(File.join(dir, "my_plugin.rb"), "File.write(#{marker.inspect}, 'ok')\n")

      described_class.load!(["my_plugin"], root: dir)
      expect(File.read(marker)).to eq("ok")

      expect { described_class.load!(["definitely_missing_hurui_plugin_xyz"], root: dir) }
        .to raise_error(Hurui::ConfigurationError, /Failed to require plugin/)
    end
  end
end
