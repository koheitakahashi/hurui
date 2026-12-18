# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Hurui::SubjectExtractor and Hurui::Mutator" do
  let(:source) do
    <<~RUBY
      # frozen_string_literal: true

      module Billing
        class Invoice
          sig { params(amount: Integer).returns(Symbol) }
          def tier(amount, tax: 10)
            logger.info("computing tier")
            return :zero if amount <= 0

            total = amount + (amount * tax) / 100
            total >= 1000 ? :vip : :standard
          end

          def self.active?(flags)
            flags.any? && !flags.empty?
          end

          # hurui:disable
          def skipped_method
            1 + 2
          end

          private

          def secret_helper(list)
            list.compact.uniq
          end
        end
      end
    RUBY
  end

  let(:index) { Hurui::SourceIndex.new(source) }
  let(:subjects) { Hurui::SubjectExtractor.extract("lib/billing/invoice.rb", source, source_index: index) }

  it "extracts namespaces, singleton methods, visibility, and skips disabled/Sorbet sig" do
    names = subjects.map(&:name)
    expect(names).to eq([
                          "Billing::Invoice#tier",
                          "Billing::Invoice.active?",
                          "Billing::Invoice#secret_helper"
                        ])
    expect(subjects.find { |subject| subject.name == "Billing::Invoice#secret_helper" }.visibility).to eq(:private)
    expect(subjects.find { |subject| subject.name == "Billing::Invoice.active?" }.singleton?).to be(true)
  end

  it "generates thorough default mutations and a smaller light profile" do
    tier = subjects.first
    default_muts = Hurui::Mutator.generate(tier, source, source_index: index)
    light_muts = Hurui::Mutator.generate(tier, source, source_index: index, light: true)

    ops = default_muts.map(&:operator).uniq
    expect(ops).to include(:comparison_operator, :arithmetic_operator, :ternary_branch, :return_value_nil, :default_arg_nil, :binary_operand_promotion, :symbol_literal)
    expect(default_muts.length).to be > light_muts.length
    expect(light_muts.map(&:operator)).not_to include(:binary_operand_promotion, :symbol_literal, :call_to_nil)
  end

  it "respects --skip-sites logging and line_ranges" do
    tier = subjects.first
    all_muts = Hurui::Mutator.generate(tier, source, source_index: index)
    no_log_muts = Hurui::Mutator.generate(tier, source, source_index: index, skip_sites: ["logging"])
    expect(no_log_muts.length).to be < all_muts.length

    line_only = Hurui::Mutator.generate(tier, source, source_index: index, line_ranges: [8..8])
    expect(line_only).not_to be_empty
    expect(line_only.all? { |mutation| mutation.line == 8 || mutation.end_line == 8 }).to be(true)
  end

  it "emits a method_body_raise probe mutation when probe_first is enabled" do
    tier = subjects.first
    muts = Hurui::Mutator.generate(tier, source, source_index: index, probe_first: true)
    expect(muts.first.operator).to eq(:method_body_raise)
  end

  it "produces syntactically valid Ruby for every mutation across default and light profiles" do
    subjects.each do |subj|
      [false, true].each do |light|
        muts = Hurui::Mutator.generate(subj, source, source_index: index, light: light, probe_first: true)
        muts.each do |mutation|
          mutated_src = mutation.apply_to(source)
          expect(Prism.parse_success?(mutated_src)).to be(true), "Invalid syntax for #{mutation.operator} at line #{mutation.line}: #{mutation.replacement.inspect}"
        end
      end
    end
  end

  it "never emits syntactically invalid mutations for methods containing heredoc arguments" do
    heredoc_src = <<~RUBY
      class SqlRunner
        def sql
          exec(<<~SQL, 1)
            SELECT * FROM users
          SQL
        end
      end
    RUBY

    h_index = Hurui::SourceIndex.new(heredoc_src)
    subj = Hurui::SubjectExtractor.extract("sql_runner.rb", heredoc_src, source_index: h_index).first
    muts = Hurui::Mutator.generate(subj, heredoc_src, source_index: h_index, probe_first: true)

    muts.each do |mutation|
      mutated_src = mutation.apply_to(heredoc_src)
      expect(Prism.parse_success?(mutated_src)).to be(true), "Invalid syntax for #{mutation.operator}: #{mutation.replacement.inspect}"
    end
  end
end
