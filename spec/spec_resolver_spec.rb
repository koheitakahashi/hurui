# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"

RSpec.describe Hurui::SpecResolver do
  it "resolves 1:1 mirrors, controller->request specs, grouped dirs, parent fallbacks, and spec_mappings" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p(%w[app/models/order app/controllers spec/models/item spec/requests spec/custom])
        File.write("spec/models/user_spec.rb", "")
        File.write("spec/requests/orders_spec.rb", "")
        File.write("spec/models/item/pricing_spec.rb", "")
        File.write("spec/models/item/tax_spec.rb", "")
        File.write("spec/models/order_spec.rb", "")
        File.write("spec/custom/special_spec.rb", "")

        cfg = Hurui::Config.new(
          skip_config_file: true,
          spec_mappings: { "app/models/special.rb" => ["spec/custom/special_spec.rb"] }
        )
        resolver = described_class.new(cfg)

        expect(resolver.resolve("app/models/user.rb")).to eq(["spec/models/user_spec.rb"])
        expect(resolver.resolve("app/controllers/orders_controller.rb")).to eq(["spec/requests/orders_spec.rb"])
        expect(resolver.resolve("app/models/item.rb")).to eq(["spec/models/item/pricing_spec.rb", "spec/models/item/tax_spec.rb"])
        expect(resolver.resolve("app/models/order/line.rb")).to eq(["spec/models/order_spec.rb"])
        expect(resolver.resolve("app/models/special.rb")).to eq(["spec/custom/special_spec.rb"])
        expect(resolver.resolve("app/models/unknown.rb")).to eq([])
      end
    end
  end

  it "supports fallback_to_full_suite and explicit spec_files" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("spec/models")
        File.write("spec/models/a_spec.rb", "")
        File.write("spec/models/b_spec.rb", "")

        cfg_fb = Hurui::Config.new(skip_config_file: true, fallback_to_full_suite: true)
        expect(described_class.new(cfg_fb).resolve("app/models/mystery.rb")).to eq(["spec/models/a_spec.rb", "spec/models/b_spec.rb"])

        cfg_exp = Hurui::Config.new(skip_config_file: true, spec_files: ["spec/models/b_spec.rb"])
        expect(described_class.new(cfg_exp).resolve("app/models/mystery.rb")).to eq(["spec/models/b_spec.rb"])
      end
    end
  end

  it "supports glob/directory spec_mappings, combines direct+grouped specs, and avoids deep basename false matches" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "spec/services"))
      FileUtils.mkdir_p(File.join(dir, "spec/models/order"))
      File.write(File.join(dir, "spec/services/billing_spec.rb"), "")
      File.write(File.join(dir, "spec/models/order_spec.rb"), "")
      File.write(File.join(dir, "spec/models/order/discount_spec.rb"), "")
      File.write(File.join(dir, "spec/validator_spec.rb"), "")
      FileUtils.mkdir_p(File.join(dir, "spec/reporter"))
      File.write(File.join(dir, "spec/reporter/text_spec.rb"), "")

      cfg = Hurui::Config.new(
        skip_config_file: true,
        root: dir,
        spec_mappings: { "app/services/**/*.rb" => ["spec/services/"] }
      )
      resolver = described_class.new(cfg)

      expect(resolver.resolve("app/services/billing/charge.rb")).to eq(["spec/services/billing_spec.rb"])
      expect(resolver.resolve("app/models/order.rb")).to eq(["spec/models/order_spec.rb", "spec/models/order/discount_spec.rb"])
      expect(resolver.resolve("lib/hurui/reporter/text.rb")).to eq(["spec/reporter/text_spec.rb"])
      expect(resolver.resolve("app/domain/billing/validator.rb")).to eq([])
    end
  end
end
