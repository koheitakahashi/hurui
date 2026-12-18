# frozen_string_literal: true

require "spec_helper"

RSpec.describe Hurui::Schemata do
  it "switches mutations in nanoseconds and preserves last-statement deletion return value" do
    source = <<~RUBY
      class HuruiSchemataSample
        def compute(x)
          a = x + 10
          a * 2
        end

        def self.double(n)
          n * 2
        end

        private

        def hidden_add(x)
          x + 1
        end
      end
    RUBY

    Object.class_eval(source)
    index = Hurui::SourceIndex.new(source)
    subjects = Hurui::SubjectExtractor.extract("sample.rb", source, source_index: index)
    counter = [0]
    muts = subjects.flat_map { |s| Hurui::Mutator.generate(s, source, source_index: index, id_counter: counter) }

    plan = described_class.build(source: source, subjects: subjects, mutations: muts)
    installed = described_class.install!(plan)

    obj = HuruiSchemataSample.new

    # Original behavior when $__hurui_m == 0
    $__hurui_m = 0
    expect(obj.compute(5)).to eq(30)
    expect(HuruiSchemataSample.double(4)).to eq(8)
    expect(HuruiSchemataSample.private_method_defined?(:hidden_add)).to be(true)
    expect(obj.send(:hidden_add, 4)).to eq(5)

    # Last-statement deletion (`a * 2` removed) MUST return `a` (= 15), NOT nil!
    last_del = muts.find { |m| m.subject_name == "HuruiSchemataSample#compute" && m.operator == :statement_deletion && m.line == 4 }
    expect(last_del).not_to be_nil
    expect(installed[last_del.id]).to be(true)

    $__hurui_m = last_del.id
    expect(obj.compute(5)).to eq(15)

    # Singleton mutation works
    dbl_mut = muts.find { |m| m.subject_name == "HuruiSchemataSample.double" && m.operator == :arithmetic_operator }
    expect(installed[dbl_mut.id]).to be(true)
    $__hurui_m = dbl_mut.id
    expect(HuruiSchemataSample.double(4)).to eq(2)
  ensure
    $__hurui_m = 0
    Object.send(:remove_const, :HuruiSchemataSample) if defined?(HuruiSchemataSample)
  end

  it "routes sole local-variable-drop mutations to fallback so parse-time resolution stays exact" do
    source = <<~RUBY
      class HuruiLocalVarGuardSample
        def val
          99
        end

        def run
          val = 10
          val + 1
        end
      end
    RUBY

    Object.class_eval(source)
    index = Hurui::SourceIndex.new(source)
    subjects = Hurui::SubjectExtractor.extract("lv.rb", source, source_index: index)
    run_subj = subjects.find { |s| s.method_name == "run" }
    muts = Hurui::Mutator.generate(run_subj, source, source_index: index)

    plan = described_class.build(source: source, subjects: [run_subj], mutations: muts)
    del_assign = muts.find { |m| m.operator == :statement_deletion && m.line == 7 }

    expect(del_assign).not_to be_nil
    # Must NOT be in inline schemata; must be in fallback so `val` resolves to method `val` (99), not nil!
    expect(plan.schemata?(del_assign.id)).to be(false)
    fb = plan.fallback_for(del_assign.id)
    expect(fb).not_to be_nil

    obj = HuruiLocalVarGuardSample.new
    expect(obj.run).to eq(11)

    described_class.apply_fallback(fb)
    expect(obj.run).to eq(100)

    described_class.restore_fallback(fb)
    expect(obj.run).to eq(11)

    # Restoring fallback must preserve compiled Schemata switching for sibling mutations on the same method!
    arith = muts.find { |m| m.operator == :arithmetic_operator }
    expect(plan.schemata?(arith.id)).to be(true)
    $__hurui_m = arith.id
    expect(obj.run).to eq(9)
  ensure
    $__hurui_m = 0
    Object.send(:remove_const, :HuruiLocalVarGuardSample) if defined?(HuruiLocalVarGuardSample)
  end

  it "updates singleton copies for module_function methods (both block and symbol forms)" do
    source = <<~RUBY
      module HuruiModuleFuncSample
        module_function

        def add(a, b)
          a + b
        end

        def sub(a, b)
          a - b
        end
        module_function :sub
      end
    RUBY

    Object.class_eval(source)
    index = Hurui::SourceIndex.new(source)
    subjects = Hurui::SubjectExtractor.extract("modfunc.rb", source, source_index: index)
    counter = [0]
    muts = subjects.flat_map { |s| Hurui::Mutator.generate(s, source, source_index: index, id_counter: counter) }

    plan = described_class.build(source: source, subjects: subjects, mutations: muts)
    installed = described_class.install!(plan)

    $__hurui_m = 0
    expect(HuruiModuleFuncSample.add(10, 3)).to eq(13)
    expect(HuruiModuleFuncSample.sub(10, 3)).to eq(7)

    add_mut = muts.find { |m| m.subject_name == "HuruiModuleFuncSample#add" && m.operator == :arithmetic_operator }
    expect(installed[add_mut.id]).to be(true)
    $__hurui_m = add_mut.id
    expect(HuruiModuleFuncSample.add(10, 3)).to eq(7)

    sub_mut = muts.find { |m| m.subject_name == "HuruiModuleFuncSample#sub" && m.operator == :arithmetic_operator }
    expect(installed[sub_mut.id]).to be(true)
    $__hurui_m = sub_mut.id
    expect(HuruiModuleFuncSample.sub(10, 3)).to eq(13)
  ensure
    $__hurui_m = 0
    Object.send(:remove_const, :HuruiModuleFuncSample) if defined?(HuruiModuleFuncSample)
  end
end
