# frozen_string_literal: true

require "spec_helper"
require "sorbet-runtime"
require "tmpdir"
require "fileutils"
require "json"
require "open3"

RSpec.describe Hurui::Sorbet do
  describe "AST extraction & T.* mutation filtering" do
    let(:source) do
      <<~RUBY
        # frozen_string_literal: true

        class SorbetAstSample
          extend T::Sig
          extend T::Helpers
          abstract!

          sig { abstract.params(x: Integer).returns(Integer) }
          def must_implement(x); end

          sig(:final) { params(a: Integer, b: T.nilable(Integer)).returns(Integer) }
          def compute(a, b)
            base = T.let(a + 10, Integer)
            extra = T.must(b)
            casted = T.cast(extra * 2, Integer)
            T.unsafe(base + casted)
          end

          sig { params(val: T.untyped).void }
          def exhaustive(val)
            case val
            when :ok then 1
            else T.absurd(val)
            end
          end
        end
      RUBY
    end

    let(:index) { Hurui::SourceIndex.new(source) }
    let(:subjects) { Hurui::SubjectExtractor.extract("lib/sorbet_ast_sample.rb", source, source_index: index) }

    it "skips sig(:final) and abstract sig stubs" do
      expect(subjects.map(&:name)).to eq(["SorbetAstSample#compute", "SorbetAstSample#exhaustive"])
    end

    it "mutates value expressions inside T.let/T.must/T.cast/T.unsafe without mutating T.* wrappers or T.absurd" do
      compute = subjects.find { |s| s.method_name == "compute" }
      muts = Hurui::Mutator.generate(compute, source, source_index: index, strict: true)

      # Inner business logic IS mutated (`a + 10` -> `a - 10`, `extra * 2` -> `extra / 2`)
      diffs = muts.map { |m| m.diff(index) }
      expect(diffs.any? { |d| d.include?("T.let(a - 10, Integer)") }).to be(true)
      expect(diffs.any? { |d| d.include?("T.cast(extra / 2, Integer)") }).to be(true)

      # T.* calls themselves are NOT replaced by `nil` even in --strict mode
      expect(muts.none? { |m| m.operator == :call_to_nil && m.diff(index).include?("-     base = T.let") }).to be(true)
      expect(muts.none? { |m| m.operator == :call_to_nil && m.diff(index).include?("-     extra = T.must") }).to be(true)

      # T.absurd is never mutated
      exhaustive = subjects.find { |s| s.method_name == "exhaustive" }
      ex_muts = Hurui::Mutator.generate(exhaustive, source, source_index: index, strict: true)
      expect(ex_muts.none? { |m| m.diff(index).include?("T.absurd") && m.operator != :statement_deletion && m.operator != :method_body_nil }).to be(true)
    end
  end

  describe "live sorbet-runtime Schemata & fallback preservation" do
    after do
      $__hurui_m = 0
      %i[HuruiSorbetChild HuruiSorbetBase HuruiSorbetFinal].each do |const|
        Object.send(:remove_const, const) if Object.const_defined?(const, false)
      end
    end

    it "preserves sig runtime checks and safely mutates final!, sig(:final), override, private, and singleton methods" do
      source = <<~RUBY
        class HuruiSorbetBase
          extend T::Sig
          extend T::Helpers

          sig { overridable.params(x: Integer).returns(Integer) }
          def calc(x)
            x + 1
          end
        end

        class HuruiSorbetChild < HuruiSorbetBase
          extend T::Sig

          sig { override.params(x: Integer).returns(Integer) }
          def calc(x)
            x * 2
          end
        end

        class HuruiSorbetFinal
          extend T::Sig
          extend T::Helpers
          final!

          sig(:final) { params(x: Integer, bonus: Integer).returns(Integer) }
          def score(x, bonus = 5)
            x + bonus
          end

          sig(:final) { params(n: Integer).returns(Integer) }
          def self.triple(n)
            n * 3
          end

          private

          sig(:final) { params(x: Integer).returns(Integer) }
          def secret(x)
            x + 10
          end
        end
      RUBY

      Object.class_eval(source)
      index = Hurui::SourceIndex.new(source)
      subjects = Hurui::SubjectExtractor.extract("sorbet_live.rb", source, source_index: index)
      counter = [0]
      muts = subjects.flat_map { |s| Hurui::Mutator.generate(s, source, source_index: index, id_counter: counter) }

      plan = Hurui::Schemata.build(source: source, subjects: subjects, mutations: muts)
      installed = Hurui::Schemata.install!(plan)

      # 1. `override` method mutates cleanly & retains runtime type check
      child = HuruiSorbetChild.new
      $__hurui_m = 0
      expect(child.calc(4)).to eq(8)
      expect { child.calc("bad") }.to raise_error(TypeError)

      calc_mut = muts.find { |m| m.subject_name == "HuruiSorbetChild#calc" && m.operator == :arithmetic_operator }
      expect(installed[calc_mut.id]).to be(true)
      $__hurui_m = calc_mut.id
      expect(child.calc(4)).to eq(2)

      # 2. `final!` + `sig(:final)` method mutates cleanly & retains runtime type check
      fin = HuruiSorbetFinal.new
      $__hurui_m = 0
      expect(fin.score(10)).to eq(15)
      expect { fin.score("bad") }.to raise_error(TypeError)

      score_nil = muts.find { |m| m.subject_name == "HuruiSorbetFinal#score" && m.operator == :method_body_nil }
      expect(installed[score_nil.id]).to be(true)
      $__hurui_m = score_nil.id
      # Returning nil from `returns(Integer)` MUST still trigger Sorbet TypeError!
      expect { fin.score(10) }.to raise_error(TypeError)

      # 3. Fallback mutation (default arg `bonus = 5` -> `bonus = nil`) applies & restores cleanly with sig intact
      $__hurui_m = 0
      default_mut = muts.find { |m| m.subject_name == "HuruiSorbetFinal#score" && m.operator == :default_arg_nil }
      fb = plan.fallback_for(default_mut.id)
      expect(fb).not_to be_nil

      Hurui::Schemata.apply_fallback(fb)
      expect { fin.score(10) }.to raise_error(TypeError) # nil violates Integer param sig!

      Hurui::Schemata.restore_fallback(fb)
      expect(fin.score(10)).to eq(15)
      expect { fin.score("bad") }.to raise_error(TypeError)

      # 4. Singleton `sig(:final)` + `def self.triple`
      expect(HuruiSorbetFinal.triple(3)).to eq(9)
      expect { HuruiSorbetFinal.triple("bad") }.to raise_error(TypeError)
      triple_mut = muts.find { |m| m.subject_name == "HuruiSorbetFinal.triple" && m.operator == :arithmetic_operator }
      $__hurui_m = triple_mut.id
      expect(HuruiSorbetFinal.triple(6)).to eq(2)

      # 5. `private` + `sig` preserves private visibility & runtime type check
      $__hurui_m = 0
      expect(HuruiSorbetFinal.private_method_defined?(:secret)).to be(true)
      expect(fin.send(:secret, 5)).to eq(15)
      expect { fin.send(:secret, "bad") }.to raise_error(TypeError)
    end
  end

  describe "end-to-end CLI execution with sorbet-runtime" do
    let(:exe) { File.expand_path("../exe/hurui", __dir__) }

    it "runs hurui end-to-end on a Sorbet final! class with T.let/T.must/sig(:final) with zero errors" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "lib"))
        FileUtils.mkdir_p(File.join(dir, "spec"))

        File.write(File.join(dir, "spec/spec_helper.rb"), <<~RUBY)
          require "sorbet-runtime"
          $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
        RUBY

        File.write(File.join(dir, "lib/typed_wallet.rb"), <<~RUBY)
          # frozen_string_literal: true

          class TypedWallet
            extend T::Sig
            extend T::Helpers
            final!

            sig(:final) { params(balance: Integer, fee: Integer).returns(Integer) }
            def withdraw(balance, fee = 10)
              return -1 if balance < 0

              net = T.let(balance - fee, Integer)
              net < 0 ? 0 : net
            end
          end
        RUBY

        File.write(File.join(dir, "spec/typed_wallet_spec.rb"), <<~RUBY)
          # frozen_string_literal: true

          require "spec_helper"
          require "typed_wallet"

          RSpec.describe TypedWallet do
            subject(:wallet) { described_class.new }

            it "handles negative balances and withdrawals with default/explicit fees" do
              expect(wallet.withdraw(-1)).to eq(-1)
              expect(wallet.withdraw(0, 0)).to eq(0)
              expect(wallet.withdraw(100)).to eq(90)
              expect(wallet.withdraw(10, 10)).to eq(0)
              expect(wallet.withdraw(9, 10)).to eq(0)
              expect(wallet.withdraw(11, 10)).to eq(1)
              expect(wallet.withdraw(50, 20)).to eq(30)
            end
          end
        RUBY

        out, err, status = Open3.capture3(
          RbConfig.ruby, exe, "run", "lib/typed_wallet.rb",
          "-j", "2", "--format", "json", "--no-progress",
          chdir: dir
        )

        expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"
        data = JSON.parse(out)
        expect(data["baseline_failed"]).to be(false)
        expect(data.dig("summary", "errors")).to eq(0)
        expect(data.dig("summary", "timeouts")).to eq(0)
        expect(data.dig("summary", "uncovered")).to eq(0)
        expect(data.dig("summary", "killed")).to be >= 18
        expect(data.dig("summary", "score")).to be >= 0.85
      end
    end
  end
end
