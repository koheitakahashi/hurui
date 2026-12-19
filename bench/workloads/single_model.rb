# frozen_string_literal: true

require "fileutils"

module HuruiBench
  module Workloads
    # Single pure-Ruby domain model workload (OrderPricing).
    module SingleModel
      SPEC_HELPER = <<~RUBY
        # frozen_string_literal: true

        $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
        require "order_pricing"

        RSpec.configure do |config|
          config.disable_monkey_patching!
        end
      RUBY

      ORDER_PRICING = <<~RUBY
        # frozen_string_literal: true

        class OrderPricing
          TAX_RATES = {
            domestic: { standard: 0.10, reduced: 0.08, exempt: 0.0 },
            eu: { standard: 0.20, reduced: 0.10, exempt: 0.0 },
            us: { standard: 0.08, reduced: 0.04, exempt: 0.0 }
          }.freeze

          FREE_SHIPPING_THRESHOLD_CENTS = 10_000
          BASE_DOMESTIC_SHIPPING_CENTS = 500
          BASE_INTERNATIONAL_SHIPPING_CENTS = 1_800
          EXPRESS_SURCHARGE_CENTS = 900

          def subtotal(items)
            return 0 if items.nil? || items.empty?

            items.sum do |item|
              quantity = item[:quantity].to_i
              price = item[:unit_price_cents].to_i
              next 0 if quantity <= 0 || price <= 0

              quantity * price
            end
          end

          def bulk_discount_rate(total_quantity)
            if total_quantity >= 50
              0.15
            elsif total_quantity >= 20
              0.10
            elsif total_quantity >= 10
              0.05
            else
              0.0
            end
          end

          def tier_discount_rate(customer_tier)
            case customer_tier
            when :platinum then 0.12
            when :gold then 0.08
            when :silver then 0.04
            else 0.0
            end
          end

          def coupon_discount(subtotal_cents, coupon)
            return 0 if coupon.nil? || subtotal_cents <= 0
            return 0 if subtotal_cents < coupon[:min_spend_cents].to_i

            discount =
              if coupon[:type] == :percent
                (subtotal_cents * coupon[:value].to_f / 100.0).round
              elsif coupon[:type] == :fixed
                coupon[:value].to_i
              else
                0
              end

            cap = coupon[:max_discount_cents]
            discount = [discount, cap].min if cap && cap > 0
            [discount, subtotal_cents].min
          end

          def eligible_for_free_shipping?(subtotal_cents, customer_tier, region: :domestic)
            return false if region != :domestic && customer_tier != :platinum
            return true if customer_tier == :platinum && subtotal_cents >= 3_000
            return true if customer_tier == :gold && subtotal_cents >= 6_000

            subtotal_cents >= FREE_SHIPPING_THRESHOLD_CENTS
          end

          def shipping_cost(subtotal_cents, weight_grams, customer_tier: :standard, express: false, region: :domestic)
            return 0 if subtotal_cents <= 0

            free = eligible_for_free_shipping?(subtotal_cents, customer_tier, region: region)
            base = free && !express ? 0 : (region == :domestic ? BASE_DOMESTIC_SHIPPING_CENTS : BASE_INTERNATIONAL_SHIPPING_CENTS)
            weight_fee = weight_grams > 5_000 ? ((weight_grams - 5_000) / 1_000.0).ceil * 250 : (weight_grams > 2_000 ? 200 : 0)
            surcharge = express ? EXPRESS_SURCHARGE_CENTS : 0
            return surcharge if free && express && region == :domestic

            base + weight_fee + surcharge
          end

          def tax_rate(region, category = :standard)
            region_rates = TAX_RATES[region] || TAX_RATES[:domestic]
            region_rates.fetch(category, region_rates[:standard])
          end

          def tax_amount(taxable_cents, region: :domestic, category: :standard)
            return 0 if taxable_cents <= 0

            (taxable_cents * tax_rate(region, category)).round
          end

          def loyalty_points_earned(final_cents, customer_tier)
            return 0 if final_cents < 100

            multiplier = customer_tier == :platinum ? 3 : (customer_tier == :gold ? 2 : 1)
            (final_cents / 100) * multiplier
          end

          def calculate(items, customer_tier: :standard, coupon: nil, express: false, region: :domestic, category: :standard)
            raw_subtotal = subtotal(items)
            total_qty = (items || []).sum { |item| [item[:quantity].to_i, 0].max }
            total_weight = (items || []).sum { |item| [item[:quantity].to_i, 0].max * [item[:weight_grams].to_i, 0].max }
            combined_rate = [bulk_discount_rate(total_qty) + tier_discount_rate(customer_tier), 0.25].min
            auto_discount = (raw_subtotal * combined_rate).round
            after_auto = raw_subtotal - auto_discount
            promo_discount = coupon_discount(after_auto, coupon)
            taxable = [after_auto - promo_discount, 0].max
            shipping = shipping_cost(taxable, total_weight, customer_tier: customer_tier, express: express, region: region)
            tax = tax_amount(taxable, region: region, category: category)
            total = taxable + shipping + tax

            {
              subtotal_cents: raw_subtotal,
              discount_cents: auto_discount + promo_discount,
              shipping_cents: shipping,
              tax_cents: tax,
              total_cents: total,
              loyalty_points: loyalty_points_earned(total, customer_tier)
            }
          end
        end
      RUBY

      ORDER_PRICING_SPEC = <<~RUBY
        # frozen_string_literal: true

        require "spec_helper"

        RSpec.describe OrderPricing do
          subject(:pricing) { described_class.new }

          it "computes subtotals ignoring invalid items" do
            expect(pricing.subtotal(nil)).to eq(0)
            expect(pricing.subtotal([])).to eq(0)
            items = [
              { quantity: 2, unit_price_cents: 1_500 },
              { quantity: 3, unit_price_cents: 400 },
              { quantity: 0, unit_price_cents: 1_000 },
              { quantity: -1, unit_price_cents: 1_000 },
              { quantity: 2, unit_price_cents: 0 }
            ]
            expect(pricing.subtotal(items)).to eq(4_200)
          end

          it "applies bulk and tier discount rates at boundaries" do
            expect(pricing.bulk_discount_rate(9)).to eq(0.0)
            expect(pricing.bulk_discount_rate(10)).to eq(0.05)
            expect(pricing.bulk_discount_rate(20)).to eq(0.10)
            expect(pricing.bulk_discount_rate(50)).to eq(0.15)
            expect(pricing.tier_discount_rate(:platinum)).to eq(0.12)
            expect(pricing.tier_discount_rate(:gold)).to eq(0.08)
            expect(pricing.tier_discount_rate(:silver)).to eq(0.04)
            expect(pricing.tier_discount_rate(:standard)).to eq(0.0)
          end

          it "applies percentage and fixed coupons with caps and min spend" do
            expect(pricing.coupon_discount(5_000, nil)).to eq(0)
            expect(pricing.coupon_discount(0, { type: :fixed, value: 500 })).to eq(0)
            expect(pricing.coupon_discount(2_999, { type: :fixed, value: 500, min_spend_cents: 3_000 })).to eq(0)
            coupon = { type: :percent, value: 15, min_spend_cents: 3_000, max_discount_cents: 1_000 }
            expect(pricing.coupon_discount(3_000, coupon)).to eq(450)
            expect(pricing.coupon_discount(10_000, coupon)).to eq(1_000)
            expect(pricing.coupon_discount(300, { type: :fixed, value: 500 })).to eq(300)
            expect(pricing.coupon_discount(2_000, { type: :other, value: 500 })).to eq(0)
          end

          it "evaluates free shipping eligibility and shipping costs" do
            expect(pricing.eligible_for_free_shipping?(10_000, :standard)).to be(true)
            expect(pricing.eligible_for_free_shipping?(9_999, :standard)).to be(false)
            expect(pricing.eligible_for_free_shipping?(6_000, :gold)).to be(true)
            expect(pricing.eligible_for_free_shipping?(3_000, :platinum, region: :eu)).to be(true)
            expect(pricing.eligible_for_free_shipping?(15_000, :gold, region: :eu)).to be(false)
            expect(pricing.shipping_cost(0, 1_000)).to eq(0)
            expect(pricing.shipping_cost(5_000, 1_500)).to eq(500)
            expect(pricing.shipping_cost(5_000, 2_500)).to eq(700)
            expect(pricing.shipping_cost(5_000, 6_500)).to eq(1_000)
            expect(pricing.shipping_cost(5_000, 1_000, region: :eu)).to eq(1_800)
            expect(pricing.shipping_cost(10_000, 6_000, express: true)).to eq(900)
          end

          it "computes taxes, loyalty points, and full calculation" do
            expect(pricing.tax_amount(0)).to eq(0)
            expect(pricing.tax_amount(1_235, region: :domestic, category: :standard)).to eq(124)
            expect(pricing.tax_amount(1_000, region: :eu, category: :reduced)).to eq(100)
            expect(pricing.tax_rate(:unknown, :standard)).to eq(0.10)
            expect(pricing.loyalty_points_earned(99, :platinum)).to eq(0)
            expect(pricing.loyalty_points_earned(1_250, :gold)).to eq(24)
            expect(pricing.loyalty_points_earned(1_250, :platinum)).to eq(36)

            items = [
              { quantity: 10, unit_price_cents: 1_000, weight_grams: 300 },
              { quantity: 2, unit_price_cents: 500, weight_grams: 100 }
            ]
            result = pricing.calculate(items, customer_tier: :gold, coupon: { type: :fixed, value: 500, min_spend_cents: 1_000 })
            expect(result).to eq(
              subtotal_cents: 11_000,
              discount_cents: 1_930,
              shipping_cents: 200,
              tax_cents: 907,
              total_cents: 10_177,
              loyalty_points: 202
            )
          end
        end
      RUBY

      def self.metadata
        {
          id: "single_model",
          name: "Single Pure-Ruby Model (OrderPricing, 10 methods)",
          hurui_targets: ["lib/order_pricing.rb"],
          evilution_targets: ["lib/order_pricing.rb"],
          mutant_args: %w[-I lib -r order_pricing OrderPricing],
          requires_gems: []
        }
      end

      def self.write_to(dir)
        files = {
          "lib/order_pricing.rb" => ORDER_PRICING,
          "spec/spec_helper.rb" => SPEC_HELPER,
          "spec/order_pricing_spec.rb" => ORDER_PRICING_SPEC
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
