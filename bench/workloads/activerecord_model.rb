# frozen_string_literal: true

require "fileutils"

module HuruiBench
  module Workloads
    # ActiveRecord + SQLite transactional workload (2 models, 2 specs).
    module ActiveRecordModel
      SPEC_HELPER = <<~RUBY
        # frozen_string_literal: true

        require "fileutils"
        require "active_record"

        $LOAD_PATH.unshift(File.expand_path("../app/models", __dir__))

        module BenchDb
          DB_PATH = File.expand_path("../db/test.sqlite3", __dir__)

          def self.connect!
            FileUtils.mkdir_p(File.dirname(DB_PATH))
            ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: DB_PATH, timeout: 10_000)
            @connected_pid = Process.pid
          end

          def self.ensure_connected!
            return if @connected_pid == Process.pid && ActiveRecord::Base.connected?

            current_db = ActiveRecord::Base.connection_db_config.database
            if current_db && current_db != DB_PATH
              @connected_pid = Process.pid
              return
            end
            ActiveRecord::Base.connection_handler.clear_all_connections!
            connect!
          rescue StandardError
            connect!
          end

          def self.migrate!
            connect!
            conn = ActiveRecord::Base.connection
            conn.execute("PRAGMA journal_mode=WAL")
            unless conn.table_exists?(:subscription_accounts)
              conn.create_table :subscription_accounts do |table|
                table.string :email, null: false
                table.string :plan, null: false, default: "starter"
                table.string :status, null: false, default: "active"
                table.integer :seats, null: false, default: 1
                table.integer :credit_cents, null: false, default: 0
                table.timestamps
              end
            end
            unless conn.table_exists?(:billing_invoices)
              conn.create_table :billing_invoices do |table|
                table.integer :subscription_account_id, null: false
                table.string :status, null: false, default: "draft"
                table.integer :subtotal_cents, null: false, default: 0
                table.integer :tax_cents, null: false, default: 0
                table.integer :amount_paid_cents, null: false, default: 0
                table.timestamps
              end
            end
          end
        end

        BenchDb.migrate! unless File.exist?(BenchDb::DB_PATH)
        BenchDb.connect!

        require "subscription_account"
        require "billing_invoice"

        RSpec.configure do |config|
          config.disable_monkey_patching!
          config.around(:each) do |example|
            BenchDb.ensure_connected!
            ActiveRecord::Base.transaction do
              example.run
              raise ActiveRecord::Rollback
            end
          end
        end
      RUBY

      SUBSCRIPTION_ACCOUNT = <<~RUBY
        # frozen_string_literal: true

        class SubscriptionAccount < ActiveRecord::Base
          PLAN_PRICES = { "starter" => 1_000, "growth" => 3_000, "enterprise" => 8_000 }.freeze
          has_many :billing_invoices, dependent: :destroy

          validates :email, presence: true
          validates :seats, numericality: { greater_than: 0 }

          def monthly_rate_cents
            base = PLAN_PRICES.fetch(plan, 1_000)
            extra_seats = [seats - 1, 0].max
            base + (extra_seats * 500)
          end

          def apply_credit!(amount_cents)
            raise ArgumentError, "credit must be positive" if amount_cents <= 0

            update!(credit_cents: credit_cents + amount_cents)
          end

          def upgrade_to!(new_plan)
            raise ArgumentError, "unknown plan" unless PLAN_PRICES.key?(new_plan)
            return false if plan == new_plan

            update!(plan: new_plan)
            true
          end
        end
      RUBY

      BILLING_INVOICE = <<~RUBY
        # frozen_string_literal: true

        class BillingInvoice < ActiveRecord::Base
          belongs_to :subscription_account

          def total_cents
            [subtotal_cents + tax_cents, 0].max
          end

          def balance_due_cents
            [total_cents - amount_paid_cents, 0].max
          end

          def paid?
            status == "paid" && balance_due_cents == 0
          end

          def record_payment!(payment_cents)
            raise ArgumentError, "payment must be positive" if payment_cents <= 0

            new_paid = amount_paid_cents + payment_cents
            next_status = new_paid >= total_cents ? "paid" : "partial"
            update!(amount_paid_cents: new_paid, status: next_status)
          end
        end
      RUBY

      SUBSCRIPTION_ACCOUNT_SPEC = <<~RUBY
        # frozen_string_literal: true

        require "spec_helper"

        RSpec.describe SubscriptionAccount do
          it "computes monthly rate, applies credits, and upgrades plans" do
            account = described_class.create!(email: "ops@example.com", plan: "starter", seats: 3)
            expect(account.monthly_rate_cents).to eq(2_000)
            account.apply_credit!(500)
            expect(account.reload.credit_cents).to eq(500)
            expect { account.apply_credit!(0) }.to raise_error(ArgumentError)
            expect(account.upgrade_to!("starter")).to be(false)
            expect(account.upgrade_to!("growth")).to be(true)
            expect(account.reload.monthly_rate_cents).to eq(4_000)
            expect { account.upgrade_to!("unknown") }.to raise_error(ArgumentError)
          end
        end
      RUBY

      BILLING_INVOICE_SPEC = <<~RUBY
        # frozen_string_literal: true

        require "spec_helper"

        RSpec.describe BillingInvoice do
          it "tracks totals, partial payments, and paid state" do
            account = SubscriptionAccount.create!(email: "billing@example.com")
            invoice = described_class.create!(subscription_account: account, subtotal_cents: 1_000, tax_cents: 100)
            expect(invoice.total_cents).to eq(1_100)
            expect(invoice.balance_due_cents).to eq(1_100)
            expect(invoice.paid?).to be(false)
            expect { invoice.record_payment!(0) }.to raise_error(ArgumentError)
            invoice.record_payment!(500)
            expect(invoice.reload.status).to eq("partial")
            expect(invoice.balance_due_cents).to eq(600)
            invoice.record_payment!(600)
            expect(invoice.reload.paid?).to be(true)
          end
        end
      RUBY

      TARGETS = %w[app/models/subscription_account.rb app/models/billing_invoice.rb].freeze

      def self.metadata
        {
          id: "activerecord",
          name: "ActiveRecord + SQLite (2 models, transactional specs)",
          hurui_targets: TARGETS,
          evilution_targets: TARGETS,
          mutant_args: %w[-I app/models -r subscription_account -r billing_invoice SubscriptionAccount BillingInvoice],
          requires_gems: %w[active_record sqlite3]
        }
      end

      def self.write_to(dir)
        files = {
          "app/models/subscription_account.rb" => SUBSCRIPTION_ACCOUNT,
          "app/models/billing_invoice.rb" => BILLING_INVOICE,
          "spec/spec_helper.rb" => SPEC_HELPER,
          "spec/models/subscription_account_spec.rb" => SUBSCRIPTION_ACCOUNT_SPEC,
          "spec/models/billing_invoice_spec.rb" => BILLING_INVOICE_SPEC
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
