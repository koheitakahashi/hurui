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

  it "exercises every built-in mutation operator in Operators::ALL with valid Ruby syntax" do
    all_ops_src = <<~RUBY
      # frozen_string_literal: true

      class AllOperatorsFixture
        def single_expr(flag)
          !flag
        end

        def logical_and_conditionals(left, right, list)
          cond_a = left && right
          cond_b = left || right
          cond_c = (left and right)
          cond_d = (left or right)
          return :empty unless cond_a

          res = cond_b ? :yes : :no
          if cond_c && cond_d
            res = :both
          end
          case res
          when :both then :matched
          else :other
          end
        end

        def literals_and_collections(count = 1, ratio = 0.0)
          zero_i = 0
          one_i = 1
          big_i = count + 5
          non_zero_f = ratio + 1.5
          label = "hello"
          sym = :tag
          pattern = /\\A[a-z]+\\z/
          incl = (1..3)
          excl = (1...3)
          arr = [zero_i, one_i, big_i, non_zero_f]
          hash = { label: label, sym: sym, pattern: pattern, incl: incl, excl: excl, arr: arr }
          [true, false, hash]
        end

        def loops_and_assignments(items)
          total = 0
          @acc ||= 0
          local_cache = nil
          local_cache ||= 10
          items.each do |val|
            next if val < 0
            break if val > 100

            total += val
            @acc += val
          end
          total + local_cache + @acc
        end

        def rescue_ensure_and_calls(obj, items)
          safe = obj&.to_s
          items.sort!
          picked = items.any? { |item| item > 0 }
          cleaned = items.compact
          begin
            risky(safe, picked, cleaned)
          rescue StandardError
            :recovered
          ensure
            @cleaned = true
          end
        end
      end
    RUBY

    all_index = Hurui::Source::Index.new(all_ops_src)
    all_subjects = Hurui::Source::SubjectExtractor.extract("lib/all_ops.rb", all_ops_src, source_index: all_index)
    counter = [0]
    all_muts = all_subjects.flat_map do |subj|
      Hurui::Mutator.generate(subj, all_ops_src, source_index: all_index, probe_first: true, id_counter: counter)
    end

    generated_ops = all_muts.map(&:operator).uniq
    missing_ops = Hurui::Mutator::Operators::ALL - generated_ops
    expect(missing_ops).to be_empty, "Untested built-in operators: #{missing_ops.inspect}"

    all_muts.each do |mutation|
      mutated_src = mutation.apply_to(all_ops_src)
      expect(Prism.parse_success?(mutated_src)).to be(true),
                                                   "Invalid syntax for #{mutation.operator} in #{mutation.subject_name} at line #{mutation.line}: #{mutation.replacement.inspect}"
    end
  end

  it "generates single-entry collection deletions, argument_removal, query chain_removal, round/upcase swaps, and regexp_anchor_removal" do
    src = <<~RUBY
      class DetectionPowerFixture
        def check(rel, val, code, &blk)
          valid = code.match?(/\\A[A-Z]+\\z/)
          ordered = rel.where(active: true).order(:id)
          summary = { valid: valid, total: val.round, label: code.upcase, items: [1, 2] }
          notify(ordered, summary, retry_count: 3, &blk)
          forward(ordered, &blk)
        end
      end
    RUBY

    index = Hurui::Source::Index.new(src)
    subj = Hurui::Source::SubjectExtractor.extract("lib/detection.rb", src, source_index: index).first
    muts = Hurui::Mutator.generate(subj, src, source_index: index, id_counter: [0])

    expect(muts.select { |mut| mut.operator == :regexp_anchor_removal }.map(&:replacement)).to include('[A-Z]+\z', '\A[A-Z]+')
    expect(muts.select { |mut| mut.operator == :chain_removal }.map(&:replacement)).to include("rel", "rel.where(active: true)", "val")
    expect(muts.select { |mut| mut.operator == :method_swap }.map(&:replacement)).to include("floor", "ceil", "downcase")
    hash_repls = muts.select { |mut| mut.operator == :hash_literal }.map(&:replacement)
    expect(hash_repls).to include("{}")
    expect(hash_repls.any? { |repl| repl.include?("valid: valid") && !repl.include?("label: code.upcase") }).to be(true)
    expect(muts.select { |mut| mut.operator == :array_literal }.map(&:replacement)).to include("[]", "[2]", "[1]")
    expect(muts.select { |mut| mut.operator == :argument_removal }.map(&:replacement)).to include("ordered, summary", "summary, retry_count: 3")
    expect(muts.select { |mut| mut.operator == :argument_removal && mut.line == 7 }).to be_empty

    muts.each do |mutation|
      expect(Prism.parse_success?(mutation.apply_to(src))).to be(true), "Invalid syntax for #{mutation.operator}: #{mutation.replacement.inspect}"
    end
  end

  it "respects backslash parity for trailing regex anchors and filters syntactically invalid regexp_anchor_removal mutations" do
    src = <<~'RUBY'
      class RegexpEdgeFixture
        def escaped_z(str)
          str.match?(/foo\\z/)
        end

        def escaped_backslash_dollar(str)
          str.match?(/foo\\$/)
        end

        def escaped_dollar(str)
          str.match?(/foo\$/)
        end

        def unparenthesized_space(str)
          str.match /\A x/
        end

        def unparenthesized_equals(str)
          str.match /^=foo/
        end

        def leading_quantifier(str)
          str.match?(/^+foo/)
        end
      end
    RUBY

    idx = Hurui::Source::Index.new(src)
    extracted = Hurui::Source::SubjectExtractor.extract("lib/regexp_edge.rb", src, source_index: idx)
    by_method = extracted.to_h { |subj| [subj.method_name, subj] }

    escaped_z_muts = Hurui::Mutator.generate(by_method["escaped_z"], src, source_index: idx, enable_operators: [:regexp_anchor_removal])
    expect(escaped_z_muts).to be_empty

    escaped_dollar_muts = Hurui::Mutator.generate(by_method["escaped_dollar"], src, source_index: idx, enable_operators: [:regexp_anchor_removal])
    expect(escaped_dollar_muts).to be_empty

    escaped_bs_dollar_muts = Hurui::Mutator.generate(by_method["escaped_backslash_dollar"], src, source_index: idx, enable_operators: [:regexp_anchor_removal])
    expect(escaped_bs_dollar_muts.map(&:replacement)).to eq(["foo\\\\"])

    %w[unparenthesized_space unparenthesized_equals leading_quantifier].each do |method_name|
      muts = Hurui::Mutator.generate(by_method[method_name], src, source_index: idx, enable_operators: [:regexp_anchor_removal])
      expect(muts).to be_empty
    end

    extracted.each do |subj|
      Hurui::Mutator.generate(subj, src, source_index: idx).each do |mutation|
        expect(Prism.parse_success?(mutation.apply_to(src))).to be(true),
                                                                "Invalid syntax for #{mutation.operator} in #{subj.name}: #{mutation.replacement.inspect}"
      end
    end
  end

  it "honors all skip_sites categories (logging, debug_output, error_messages, requires, heredocs)" do
    noisy_src = <<~RUBY
      class NoisyService
        def process(val)
          logger.warn("starting")
          puts("debug info")
          raise ArgumentError, "bad value" if val < 0
          require "json"
          msg = <<~TXT
            hello
          TXT
          msg.length + val
        end
      end
    RUBY

    n_index = Hurui::Source::Index.new(noisy_src)
    subj = Hurui::Source::SubjectExtractor.extract("lib/noisy_service.rb", noisy_src, source_index: n_index).first
    baseline_muts = Hurui::Mutator.generate(subj, noisy_src, source_index: n_index)

    %i[logging debug_output error_messages requires heredocs].each do |site|
      filtered = Hurui::Mutator.generate(subj, noisy_src, source_index: n_index, skip_sites: [site])
      expect(filtered.length).to be < baseline_muts.length, "Expected skip_sites: [#{site}] to suppress mutations"
    end
  end

  it "handles multibyte UTF-8 comments/literals, endless methods, class << self, forwarding, and empty methods" do
    edge_src = <<~RUBY
      # frozen_string_literal: true

      class EdgeSyntaxSample
        def endless_add(val) = val + 1

        def noop; end

        def greet(name)
          prefix = "こんにちは、"
          "\#{prefix}\#{name}！"
        end

        def forward_call(*args, **kwargs, &block)
          target(*args, **kwargs, &block)
        end

        def dot_forward(...)
          target(...)
        end

        class << self
          def singleton_helper(num)
            num * 2
          end
        end
      end
    RUBY

    edge_index = Hurui::Source::Index.new(edge_src)
    edge_subjects = Hurui::Source::SubjectExtractor.extract("lib/edge_syntax.rb", edge_src, source_index: edge_index)
    expect(edge_subjects.map(&:name)).to eq([
                                              "EdgeSyntaxSample#endless_add",
                                              "EdgeSyntaxSample#noop",
                                              "EdgeSyntaxSample#greet",
                                              "EdgeSyntaxSample#forward_call",
                                              "EdgeSyntaxSample#dot_forward",
                                              "EdgeSyntaxSample.singleton_helper"
                                            ])
    noop_subj = edge_subjects.find { |subj| subj.method_name == "noop" }
    expect(noop_subj.empty_body?).to be(true)
    expect(Hurui::Mutator.generate(noop_subj, edge_src, source_index: edge_index)).to be_empty

    counter = [0]
    edge_muts = edge_subjects.flat_map do |subj|
      Hurui::Mutator.generate(subj, edge_src, source_index: edge_index, id_counter: counter)
    end
    expect(edge_muts).not_to be_empty

    edge_muts.each do |mutation|
      mutated_src = mutation.apply_to(edge_src)
      expect(Prism.parse_success?(mutated_src)).to be(true),
                                                   "Invalid UTF-8/edge syntax for #{mutation.operator} in #{mutation.subject_name}: #{mutation.replacement.inspect}"
      diff = mutation.diff(edge_index)
      expect(diff).to be_a(String)
      expect(diff.encoding).to eq(Encoding::UTF_8)
    end
  end
end
