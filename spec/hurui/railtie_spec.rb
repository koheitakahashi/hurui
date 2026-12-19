# frozen_string_literal: true

require "spec_helper"
require "rake"

RSpec.describe "Hurui::Railtie" do
  it "registers the :hurui rake task when Rails::Railtie is present and avoids duplicate registration" do
    registered_blocks = []
    fake_railtie_base = Class.new do
      define_singleton_method(:rake_tasks) { |&blk| registered_blocks << blk }
    end
    fake_rails = Module.new
    fake_rails.const_set(:Railtie, fake_railtie_base)
    stub_const("Rails", fake_rails)

    Hurui.send(:remove_const, :Railtie) if Hurui.const_defined?(:Railtie, false)
    load File.expand_path("../../lib/hurui/railtie.rb", __dir__)

    expect(defined?(Hurui::Railtie)).to eq("constant")
    expect(registered_blocks.length).to eq(1)

    rake_app = Rake::Application.new
    prev_app = Rake.application
    begin
      Rake.application = rake_app
      registered_blocks.first.call
      task = rake_app.lookup(:hurui)
      expect(task).not_to be_nil
      action_count = task.actions.length

      registered_blocks.first.call
      expect(task.actions.length).to eq(action_count)
    ensure
      Rake.application = prev_app
      Hurui.send(:remove_const, :Railtie) if Hurui.const_defined?(:Railtie, false)
    end
  end

  it "does not define Hurui::Railtie when Rails::Railtie is absent" do
    hide_const("Rails") if defined?(Rails)
    expect(Hurui.const_defined?(:Railtie, false)).to be(false)
  end
end
