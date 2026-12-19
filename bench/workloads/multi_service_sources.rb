# frozen_string_literal: true

require "fileutils"

module HuruiBench
  module Workloads
    # Source definitions for the 8-class Billing pure-Ruby suite.
    module MultiServiceSources
      BILLING_ENTRY = <<~RUBY
        # frozen_string_literal: true

        require_relative "billing/money"
        require_relative "billing/tax_calculator"
        require_relative "billing/discount_engine"
        require_relative "billing/subscription_prorator"
        require_relative "billing/payment_retry_policy"
        require_relative "billing/quota_evaluator"
        require_relative "billing/invoice_builder"
        require_relative "billing/ledger_reconciler"
      RUBY

      SPEC_HELPER = <<~RUBY
        # frozen_string_literal: true

        $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
        require "billing"

        RSpec.configure do |config|
          config.disable_monkey_patching!
        end
      RUBY

      MONEY = <<~RUBY
        # frozen_string_literal: true

        module Billing
          class Money
            attr_reader :cents, :currency

            def initialize(cents, currency = "USD")
              raise ArgumentError, "currency required" if currency.nil? || currency.empty?

              @cents = cents.to_i
              @currency = currency.upcase
            end

            def zero? = @cents == 0
            def positive? = @cents > 0
            def negative? = @cents < 0

            def +(other)
              ensure_same_currency!(other)
              self.class.new(@cents + other.cents, @currency)
            end

            def -(other)
              ensure_same_currency!(other)
              self.class.new(@cents - other.cents, @currency)
            end

            def scale(factor)
              self.class.new((@cents * factor).round, @currency)
            end

            def clamp_min(floor_cents)
              self.class.new([@cents, floor_cents].max, @currency)
            end

            def ==(other)
              other.is_a?(self.class) && @cents == other.cents && @currency == other.currency
            end

            private

            def ensure_same_currency!(other)
              raise ArgumentError, "currency mismatch" unless other.currency == @currency
            end
          end
        end
      RUBY

      TAX_CALCULATOR = <<~RUBY
        # frozen_string_literal: true

        module Billing
          class TaxCalculator
            RATES = { "JP" => 0.10, "GB" => 0.20, "DE" => 0.19, "US" => 0.08 }.freeze

            def rate_for(country:, tax_exempt: false, digital: false)
              return 0.0 if tax_exempt

              base = RATES.fetch(country.to_s.upcase, 0.0)
              digital && country.to_s.upcase == "US" ? (base / 2.0) : base
            end

            def compute(money, country:, tax_exempt: false, digital: false)
              return Money.new(0, money.currency) unless money.positive?

              rate = rate_for(country: country, tax_exempt: tax_exempt, digital: digital)
              money.scale(rate)
            end
          end
        end
      RUBY

      DISCOUNT_ENGINE = <<~RUBY
        # frozen_string_literal: true

        module Billing
          class DiscountEngine
            def volume_rate(seats)
              return 0.20 if seats >= 100
              return 0.12 if seats >= 25
              return 0.05 if seats >= 5

              0.0
            end

            def apply(money, seats: 1, annual: false, promo_percent: 0)
              return Money.new(0, money.currency) unless money.positive?

              annual_bonus = annual ? 0.10 : 0.0
              promo = promo_percent.to_f.clamp(0.0, 30.0) / 100.0
              total_rate = [volume_rate(seats) + annual_bonus + promo, 0.35].min
              discount = money.scale(total_rate)
              (money - discount).clamp_min(0)
            end
          end
        end
      RUBY

      SUBSCRIPTION_PRORATOR = <<~RUBY
        # frozen_string_literal: true

        module Billing
          class SubscriptionProrator
            def prorate(plan_price, remaining_days:, total_days:)
              return Money.new(0, plan_price.currency) if remaining_days <= 0 || total_days <= 0
              return plan_price if remaining_days >= total_days

              plan_price.scale(remaining_days.to_f / total_days)
            end

            def upgrade_delta(old_price, new_price, remaining_days:, total_days:)
              unused = prorate(old_price, remaining_days: remaining_days, total_days: total_days)
              replacement = prorate(new_price, remaining_days: remaining_days, total_days: total_days)
              (replacement - unused).clamp_min(0)
            end
          end
        end
      RUBY

      PAYMENT_RETRY_POLICY = <<~RUBY
        # frozen_string_literal: true

        module Billing
          class PaymentRetryPolicy
            RETRYABLE = %i[network_error rate_limited temporary_decline].freeze
            MAX_ATTEMPTS = 4

            def retry?(attempt:, reason:)
              return false if attempt >= MAX_ATTEMPTS

              RETRYABLE.include?(reason)
            end

            def backoff_seconds(attempt)
              return 0 if attempt <= 0

              base = 60 * (2**(attempt - 1))
              [base, 1_800].min
            end
          end
        end
      RUBY

      QUOTA_EVALUATOR = <<~RUBY
        # frozen_string_literal: true

        module Billing
          class QuotaEvaluator
            def usage_ratio(used:, limit:)
              return 1.0 if limit <= 0

              (used.to_f / limit).round(4)
            end

            def status(used:, limit:)
              return :exceeded if used >= limit

              ratio = usage_ratio(used: used, limit: limit)
              return :critical if ratio >= 0.90
              return :warning if ratio >= 0.75

              :ok
            end

            def overage_units(used:, limit:, block_size: 100)
              return 0 if used <= limit || block_size <= 0

              ((used - limit).to_f / block_size).ceil * block_size
            end
          end
        end
      RUBY

      INVOICE_BUILDER = <<~RUBY
        # frozen_string_literal: true

        module Billing
          class InvoiceBuilder
            def initialize(tax_calculator: TaxCalculator.new, discount_engine: DiscountEngine.new)
              @tax_calculator = tax_calculator
              @discount_engine = discount_engine
            end

            def build(line_items:, country:, seats: 1, annual: false, currency: "USD")
              gross = line_items.reduce(Money.new(0, currency)) do |acc, item|
                qty = [item[:quantity].to_i, 0].max
                price = [item[:unit_cents].to_i, 0].max
                acc + Money.new(qty * price, currency)
              end
              discounted = @discount_engine.apply(gross, seats: seats, annual: annual)
              tax = @tax_calculator.compute(discounted, country: country)
              { gross: gross, discounted: discounted, tax: tax, total: discounted + tax }
            end
          end
        end
      RUBY

      LEDGER_RECONCILER = <<~RUBY
        # frozen_string_literal: true

        module Billing
          class LedgerReconciler
            def net_balance(entries)
              entries.sum { |entry| entry[:kind] == :credit ? entry[:cents].to_i : -entry[:cents].to_i }
            end

            def balanced?(entries, tolerance: 0)
              net_balance(entries).abs <= tolerance
            end

            def discrepancies(expected_by_id, actual_by_id)
              keys = (expected_by_id.keys + actual_by_id.keys).uniq.sort
              keys.filter_map do |record_id|
                delta = actual_by_id.fetch(record_id, 0) - expected_by_id.fetch(record_id, 0)
                { id: record_id, delta: delta } unless delta == 0
              end
            end
          end
        end
      RUBY
    end
  end
end
