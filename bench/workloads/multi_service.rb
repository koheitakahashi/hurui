# frozen_string_literal: true

require "fileutils"
require_relative "multi_service_sources"

module HuruiBench
  module Workloads
    # Multi-class pure-Ruby Billing suite workload (8 classes, 8 spec files).
    module MultiService
      MONEY_SPEC = <<~RUBY
        # frozen_string_literal: true

        require "spec_helper"

        RSpec.describe Billing::Money do
          it "validates currency, arithmetic, predicates, and clamping" do
            expect { described_class.new(100, "") }.to raise_error(ArgumentError)
            ten = described_class.new(1_000, "usd")
            five = described_class.new(500, "USD")
            expect((ten + five).cents).to eq(1_500)
            expect((ten - five).cents).to eq(500)
            expect(ten.scale(0.15).cents).to eq(150)
            expect(described_class.new(-50).clamp_min(0).cents).to eq(0)
            expect(described_class.new(0).zero?).to be(true)
            expect(ten.positive?).to be(true)
            expect(described_class.new(-1).negative?).to be(true)
            expect(ten == described_class.new(1_000, "USD")).to be(true)
            expect { ten + described_class.new(100, "EUR") }.to raise_error(ArgumentError)
          end
        end
      RUBY

      TAX_CALCULATOR_SPEC = <<~RUBY
        # frozen_string_literal: true

        require "spec_helper"

        RSpec.describe Billing::TaxCalculator do
          subject(:calc) { described_class.new }

          it "computes regional and digital tax rates" do
            expect(calc.rate_for(country: "JP")).to eq(0.10)
            expect(calc.rate_for(country: "JP", tax_exempt: true)).to eq(0.0)
            expect(calc.rate_for(country: "US", digital: true)).to eq(0.04)
            expect(calc.rate_for(country: "ZZ")).to eq(0.0)
            expect(calc.compute(Billing::Money.new(1_000), country: "GB").cents).to eq(200)
            expect(calc.compute(Billing::Money.new(0), country: "GB").cents).to eq(0)
          end
        end
      RUBY

      DISCOUNT_ENGINE_SPEC = <<~RUBY
        # frozen_string_literal: true

        require "spec_helper"

        RSpec.describe Billing::DiscountEngine do
          subject(:engine) { described_class.new }

          it "applies volume, annual, and capped promo discounts" do
            expect(engine.volume_rate(4)).to eq(0.0)
            expect(engine.volume_rate(5)).to eq(0.05)
            expect(engine.volume_rate(25)).to eq(0.12)
            expect(engine.volume_rate(100)).to eq(0.20)
            expect(engine.apply(Billing::Money.new(0), seats: 10).cents).to eq(0)
            expect(engine.apply(Billing::Money.new(10_000), seats: 25, annual: true).cents).to eq(7_800)
            expect(engine.apply(Billing::Money.new(10_000), seats: 100, annual: true, promo_percent: 25).cents).to eq(6_500)
          end
        end
      RUBY

      SUBSCRIPTION_PRORATOR_SPEC = <<~RUBY
        # frozen_string_literal: true

        require "spec_helper"

        RSpec.describe Billing::SubscriptionProrator do
          subject(:prorator) { described_class.new }

          it "prorates plans and upgrade deltas" do
            starter = Billing::Money.new(3_000)
            pro = Billing::Money.new(9_000)
            expect(prorator.prorate(starter, remaining_days: 0, total_days: 30).cents).to eq(0)
            expect(prorator.prorate(starter, remaining_days: 30, total_days: 30).cents).to eq(3_000)
            expect(prorator.prorate(starter, remaining_days: 15, total_days: 30).cents).to eq(1_500)
            expect(prorator.upgrade_delta(starter, pro, remaining_days: 10, total_days: 30).cents).to eq(2_000)
            expect(prorator.upgrade_delta(pro, starter, remaining_days: 10, total_days: 30).cents).to eq(0)
          end
        end
      RUBY

      PAYMENT_RETRY_POLICY_SPEC = <<~RUBY
        # frozen_string_literal: true

        require "spec_helper"

        RSpec.describe Billing::PaymentRetryPolicy do
          subject(:policy) { described_class.new }

          it "decides retry eligibility and exponential backoff" do
            expect(policy.retry?(attempt: 1, reason: :network_error)).to be(true)
            expect(policy.retry?(attempt: 4, reason: :network_error)).to be(false)
            expect(policy.retry?(attempt: 1, reason: :fraud_suspected)).to be(false)
            expect(policy.backoff_seconds(0)).to eq(0)
            expect(policy.backoff_seconds(1)).to eq(60)
            expect(policy.backoff_seconds(3)).to eq(240)
            expect(policy.backoff_seconds(10)).to eq(1_800)
          end
        end
      RUBY

      QUOTA_EVALUATOR_SPEC = <<~RUBY
        # frozen_string_literal: true

        require "spec_helper"

        RSpec.describe Billing::QuotaEvaluator do
          subject(:evaluator) { described_class.new }

          it "classifies usage thresholds and bills overages" do
            expect(evaluator.usage_ratio(used: 10, limit: 0)).to eq(1.0)
            expect(evaluator.status(used: 50, limit: 100)).to eq(:ok)
            expect(evaluator.status(used: 75, limit: 100)).to eq(:warning)
            expect(evaluator.status(used: 90, limit: 100)).to eq(:critical)
            expect(evaluator.status(used: 100, limit: 100)).to eq(:exceeded)
            expect(evaluator.overage_units(used: 100, limit: 100)).to eq(0)
            expect(evaluator.overage_units(used: 101, limit: 100, block_size: 50)).to eq(50)
          end
        end
      RUBY

      INVOICE_BUILDER_SPEC = <<~RUBY
        # frozen_string_literal: true

        require "spec_helper"

        RSpec.describe Billing::InvoiceBuilder do
          subject(:builder) { described_class.new }

          it "builds invoice totals with discounts and taxes" do
            items = [{ quantity: 2, unit_cents: 5_000 }, { quantity: -1, unit_cents: 999 }]
            invoice = builder.build(line_items: items, country: "JP", seats: 5, annual: true)
            expect(invoice[:gross].cents).to eq(10_000)
            expect(invoice[:discounted].cents).to eq(8_500)
            expect(invoice[:tax].cents).to eq(850)
            expect(invoice[:total].cents).to eq(9_350)
          end
        end
      RUBY

      LEDGER_RECONCILER_SPEC = <<~RUBY
        # frozen_string_literal: true

        require "spec_helper"

        RSpec.describe Billing::LedgerReconciler do
          subject(:reconciler) { described_class.new }

          it "reconciles net balances and discrepancies" do
            entries = [{ kind: :credit, cents: 500 }, { kind: :debit, cents: 495 }]
            expect(reconciler.net_balance(entries)).to eq(5)
            expect(reconciler.balanced?(entries, tolerance: 5)).to be(true)
            expect(reconciler.balanced?(entries, tolerance: 4)).to be(false)
            diffs = reconciler.discrepancies({ a: 100, b: 200 }, { a: 100, b: 180, c: 50 })
            expect(diffs).to eq([{ id: :b, delta: -20 }, { id: :c, delta: 50 }])
          end
        end
      RUBY

      LIB_FILES = %w[
        lib/billing/money.rb
        lib/billing/tax_calculator.rb
        lib/billing/discount_engine.rb
        lib/billing/subscription_prorator.rb
        lib/billing/payment_retry_policy.rb
        lib/billing/quota_evaluator.rb
        lib/billing/invoice_builder.rb
        lib/billing/ledger_reconciler.rb
      ].freeze

      def self.metadata
        {
          id: "multi_service",
          name: "Multi-Class Pure-Ruby Suite (Billing::*, 8 classes)",
          hurui_targets: ["lib/billing"],
          evilution_targets: LIB_FILES,
          mutant_args: %w[-I lib -r billing Billing*],
          requires_gems: []
        }
      end

      def self.write_to(dir)
        files = {
          "lib/billing.rb" => MultiServiceSources::BILLING_ENTRY,
          "lib/billing/money.rb" => MultiServiceSources::MONEY,
          "lib/billing/tax_calculator.rb" => MultiServiceSources::TAX_CALCULATOR,
          "lib/billing/discount_engine.rb" => MultiServiceSources::DISCOUNT_ENGINE,
          "lib/billing/subscription_prorator.rb" => MultiServiceSources::SUBSCRIPTION_PRORATOR,
          "lib/billing/payment_retry_policy.rb" => MultiServiceSources::PAYMENT_RETRY_POLICY,
          "lib/billing/quota_evaluator.rb" => MultiServiceSources::QUOTA_EVALUATOR,
          "lib/billing/invoice_builder.rb" => MultiServiceSources::INVOICE_BUILDER,
          "lib/billing/ledger_reconciler.rb" => MultiServiceSources::LEDGER_RECONCILER,
          "spec/spec_helper.rb" => MultiServiceSources::SPEC_HELPER,
          "spec/billing/money_spec.rb" => MONEY_SPEC,
          "spec/billing/tax_calculator_spec.rb" => TAX_CALCULATOR_SPEC,
          "spec/billing/discount_engine_spec.rb" => DISCOUNT_ENGINE_SPEC,
          "spec/billing/subscription_prorator_spec.rb" => SUBSCRIPTION_PRORATOR_SPEC,
          "spec/billing/payment_retry_policy_spec.rb" => PAYMENT_RETRY_POLICY_SPEC,
          "spec/billing/quota_evaluator_spec.rb" => QUOTA_EVALUATOR_SPEC,
          "spec/billing/invoice_builder_spec.rb" => INVOICE_BUILDER_SPEC,
          "spec/billing/ledger_reconciler_spec.rb" => LEDGER_RECONCILER_SPEC
        }
        files.each do |relative_path, content|
          full_path = File.join(dir, relative_path)
          FileUtils.mkdir_p(File.dirname(full_path))
          File.write(full_path, content)
        end
      end
    end
  end
end
