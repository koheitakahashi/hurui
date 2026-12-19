# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Hurui::Source::SubjectExtractor and Hurui::Mutator" do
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

  let(:index) { Hurui::Source::Index.new(source) }
  let(:subjects) { Hurui::Source::SubjectExtractor.extract("lib/billing/invoice.rb", source, source_index: index) }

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

    h_index = Hurui::Source::Index.new(heredoc_src)
    subj = Hurui::Source::SubjectExtractor.extract("sql_runner.rb", heredoc_src, source_index: h_index).first
    muts = Hurui::Mutator.generate(subj, heredoc_src, source_index: h_index, probe_first: true)

    muts.each do |mutation|
      mutated_src = mutation.apply_to(heredoc_src)
      expect(Prism.parse_success?(mutated_src)).to be(true), "Invalid syntax for #{mutation.operator}: #{mutation.replacement.inspect}"
    end
    expect(muts.any? { |mutation| mutation.operator == :string_literal }).to be(true)

    skipped = Hurui::Mutator.generate(subj, heredoc_src, source_index: h_index, skip_sites: [:heredocs])
    expect(skipped.none? { |mutation| mutation.operator == :string_literal }).to be(true)
  end

  it "handles disable directives above Sorbet sig, block disable/enable, operator disable, private :sym, and ::TopLevel" do
    src = <<~RUBY
      module Outer
        class ::TopLevel
          def root_method
            1 + 2
          end
        end

        class Demo
          # hurui:disable
          sig { params(x: Integer).returns(Integer) }
          def skipped_with_sig(x)
            x + 1
          end

          # hurui:disable comparison_operator
          def partial_disable(x)
            x >= 10 ? x + 1 : 0
          end

          # hurui:disable
          def block_skipped_a
            1 + 1
          end

          def block_skipped_b
            2 + 2
          end
          # hurui:enable

          def vis_priv
            1
          end
          private :vis_priv

          def self.vis_class_priv
            2
          end
          private_class_method :vis_class_priv
        end
      end
    RUBY

    idx = Hurui::Source::Index.new(src)
    res = Hurui::Source::SubjectExtractor.extract_with_stats("lib/demo.rb", src, source_index: idx)
    expect(res.disabled_count).to eq(3)
    expect(res.subjects.map(&:name)).to eq([
                                             "TopLevel#root_method",
                                             "Outer::Demo#partial_disable",
                                             "Outer::Demo#vis_priv",
                                             "Outer::Demo.vis_class_priv"
                                           ])

    expect(res.subjects.find { |subj| subj.method_name == "vis_priv" }.visibility).to eq(:private)
    expect(res.subjects.find { |subj| subj.method_name == "vis_class_priv" }.visibility).to eq(:private)

    partial = res.subjects.find { |subj| subj.method_name == "partial_disable" }
    partial_muts = Hurui::Mutator.generate(partial, src, source_index: idx)
    expect(partial_muts.map(&:operator)).not_to include(:comparison_operator)
    expect(partial_muts.map(&:operator)).to include(:arithmetic_operator)
  end

  it "keeps standalone # hurui:disable scoped to one method even with block disable/enable, honors reason comments, and extracts private_class_method def self.foo" do
    src = <<~RUBY
      class Demo
        # hurui:disable legacy workaround
        def a
          1 + 1
        end

        def b
          2 + 2
        end

        # hurui:disable
        def c
          3 + 3
        end
        # hurui:enable

        # hurui:disable
        def d
          4 + 4
        end

        def e
          5 + 5
        end

        private_class_method def self.secret
          6 + 6
        end
      end
    RUBY

    idx = Hurui::Source::Index.new(src)
    res = Hurui::Source::SubjectExtractor.extract_with_stats("lib/demo.rb", src, source_index: idx)
    expect(res.disabled_count).to eq(3)
    expect(res.subjects.map(&:name)).to eq(%w[Demo#b Demo#e Demo.secret])
    expect(res.subjects.find { |subj| subj.name == "Demo.secret" }.visibility).to eq(:private)
  end

  it "supports enable_operators, disable_operators, custom registered operators, and light-profile override" do
    tier = subjects.first
    only_cmp = Hurui::Mutator.generate(tier, source, source_index: index, enable_operators: [:comparison_operator])
    expect(only_cmp).not_to be_empty
    expect(only_cmp.map(&:operator).uniq).to eq([:comparison_operator])

    no_cmp = Hurui::Mutator.generate(tier, source, source_index: index, disable_operators: [:comparison_operator])
    expect(no_cmp.map(&:operator)).not_to include(:comparison_operator)

    Hurui.register_operator(:custom_noop_test) do |def_node, ctx|
      expect(ctx).to be_a(Hurui::Mutator::Context)
      expect(ctx.subject).to be_a(Hurui::Subject)
      expect(ctx.subject).to eq(tier.to_public_subject)
      expect(ctx.source).to eq(source)
      ctx.emit_node(def_node.body, "999", whole_body: true)
    end
    begin
      custom_muts = Hurui::Mutator.generate(tier, source, source_index: index, enable_operators: [:custom_noop_test])
      expect(custom_muts.map(&:operator)).to eq([:custom_noop_test])
      expect(Hurui.operators.count(:custom_noop_test)).to eq(1)
    ensure
      Hurui.unregister_operator(:custom_noop_test)
    end

    expect do
      Hurui.register_operator(:comparison_operator) { |_node, _ctx| nil }
    end.to raise_error(Hurui::ConfigurationError, /built-in operator/)

    light_override = Hurui::Mutator.generate(tier, source, source_index: index, light: true, enable_operators: [:call_to_nil])
    expect(light_override).not_to be_empty
    expect(light_override.map(&:operator).uniq).to eq([:call_to_nil])
  end

  it "warns instead of silently disabling whole methods on typos in # hurui:disable and warns on syntax errors" do
    require "stringio"
    err_io = StringIO.new
    logger = Hurui::Support::Logger.new(io: err_io)

    typo_src = <<~RUBY
      class TypoDemo
        # hurui:disable comparison_operater
        def check(val)
          val >= 10
        end

        # hurui:disable -- intentionally skipped
        def skipped
          1 + 1
        end
      end
    RUBY

    res = Hurui::Source::SubjectExtractor.extract_with_stats("lib/typo_demo.rb", typo_src, logger: logger)
    expect(res.subjects.map(&:name)).to eq(["TypoDemo#check"])
    expect(res.disabled_count).to eq(1)
    expect(err_io.string).to include("Unknown operator(s)")
    expect(err_io.string).to include("comparison_operater")
    expect(err_io.string).to include("comparison_operator")

    syntax_io = StringIO.new
    syntax_logger = Hurui::Support::Logger.new(io: syntax_io)
    bad_res = Hurui::Source::SubjectExtractor.extract_with_stats("lib/broken.rb", "def broken(\n", logger: syntax_logger)
    expect(bad_res.subjects).to be_empty
    expect(syntax_io.string).to include("Syntax error in lib/broken.rb")
  end
end
