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
    index = Hurui::Source::Index.new(source)
    subjects = Hurui::Source::SubjectExtractor.extract("sample.rb", source, source_index: index)
    counter = [0]
    muts = subjects.flat_map { |subject| Hurui::Mutator.generate(subject, source, source_index: index, id_counter: counter) }

    plan = described_class.build(source: source, subjects: subjects, mutations: muts)
    installed = described_class.install!(plan)

    obj = HuruiSchemataSample.new

    $__hurui_m = 0
    expect(obj.compute(5)).to eq(30)
    expect(HuruiSchemataSample.double(4)).to eq(8)
    expect(HuruiSchemataSample.private_method_defined?(:hidden_add)).to be(true)
    expect(obj.send(:hidden_add, 4)).to eq(5)

    last_del = muts.find { |mutation| mutation.subject_name == "HuruiSchemataSample#compute" && mutation.operator == :statement_deletion && mutation.line == 4 }
    expect(last_del).not_to be_nil
    expect(installed.schemata?(last_del.id)).to be(true)

    $__hurui_m = last_del.id
    expect(obj.compute(5)).to eq(15)

    dbl_mut = muts.find { |mutation| mutation.subject_name == "HuruiSchemataSample.double" && mutation.operator == :arithmetic_operator }
    expect(installed.schemata?(dbl_mut.id)).to be(true)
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
    index = Hurui::Source::Index.new(source)
    subjects = Hurui::Source::SubjectExtractor.extract("lv.rb", source, source_index: index)
    run_subj = subjects.find { |subject| subject.method_name == "run" }
    muts = Hurui::Mutator.generate(run_subj, source, source_index: index)

    plan = described_class.build(source: source, subjects: [run_subj], mutations: muts)
    del_assign = muts.find { |mutation| mutation.operator == :statement_deletion && mutation.line == 7 }

    expect(del_assign).not_to be_nil
    expect(plan.schemata?(del_assign.id)).to be(false)
    fb = plan.fallback_for(del_assign.id)
    expect(fb).not_to be_nil

    obj = HuruiLocalVarGuardSample.new
    expect(obj.run).to eq(11)

    described_class.apply_fallback(fb)
    expect(obj.run).to eq(100)

    described_class.restore_fallback(fb)
    expect(obj.run).to eq(11)

    arith = muts.find { |mutation| mutation.operator == :arithmetic_operator }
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
    index = Hurui::Source::Index.new(source)
    subjects = Hurui::Source::SubjectExtractor.extract("modfunc.rb", source, source_index: index)
    counter = [0]
    muts = subjects.flat_map { |subject| Hurui::Mutator.generate(subject, source, source_index: index, id_counter: counter) }

    plan = described_class.build(source: source, subjects: subjects, mutations: muts)
    installed = described_class.install!(plan)

    $__hurui_m = 0
    expect(HuruiModuleFuncSample.add(10, 3)).to eq(13)
    expect(HuruiModuleFuncSample.sub(10, 3)).to eq(7)

    add_mut = muts.find { |mutation| mutation.subject_name == "HuruiModuleFuncSample#add" && mutation.operator == :arithmetic_operator }
    expect(installed.schemata?(add_mut.id)).to be(true)
    $__hurui_m = add_mut.id
    expect(HuruiModuleFuncSample.add(10, 3)).to eq(7)

    sub_mut = muts.find { |mutation| mutation.subject_name == "HuruiModuleFuncSample#sub" && mutation.operator == :arithmetic_operator }
    expect(installed.schemata?(sub_mut.id)).to be(true)
    $__hurui_m = sub_mut.id
    expect(HuruiModuleFuncSample.sub(10, 3)).to eq(13)
  ensure
    $__hurui_m = 0
    Object.send(:remove_const, :HuruiModuleFuncSample) if defined?(HuruiModuleFuncSample)
  end

  it "preserves lexical Module.nesting constant lookups for nested instance and singleton methods" do
    source = <<~RUBY
      module HuruiNestOuter
        module Inner
          class Sibling
            def self.label(n)
              "sib-\#{n}"
            end
          end

          class Target
            def build(n)
              Sibling.label(n + 1)
            end

            def self.build_class(n)
              Sibling.label(n + 2)
            end

            def fallback_build(n = 5)
              Sibling.label(n + 3)
            end
          end
        end
      end
    RUBY

    Kernel.eval(source, TOPLEVEL_BINDING) # rubocop:disable Security/Eval
    index = Hurui::Source::Index.new(source)
    subjects = Hurui::Source::SubjectExtractor.extract("nested.rb", source, source_index: index)
    counter = [0]
    muts = subjects.flat_map { |subject| Hurui::Mutator.generate(subject, source, source_index: index, id_counter: counter) }

    plan = described_class.build(source: source, subjects: subjects, mutations: muts)
    installed = described_class.install!(plan)

    obj = HuruiNestOuter::Inner::Target.new

    $__hurui_m = 0
    expect(obj.build(10)).to eq("sib-11")
    expect(HuruiNestOuter::Inner::Target.build_class(10)).to eq("sib-12")
    expect(obj.fallback_build).to eq("sib-8")

    inst_mut = muts.find { |mutation| mutation.subject_name == "HuruiNestOuter::Inner::Target#build" && mutation.operator == :arithmetic_operator }
    expect(installed.schemata?(inst_mut.id)).to be(true)
    $__hurui_m = inst_mut.id
    expect(obj.build(10)).to eq("sib-9")

    sing_mut = muts.find { |mutation| mutation.subject_name == "HuruiNestOuter::Inner::Target.build_class" && mutation.operator == :arithmetic_operator }
    expect(installed.schemata?(sing_mut.id)).to be(true)
    $__hurui_m = sing_mut.id
    expect(HuruiNestOuter::Inner::Target.build_class(10)).to eq("sib-8")

    $__hurui_m = 0
    fb_mut = muts.find { |mutation| mutation.subject_name == "HuruiNestOuter::Inner::Target#fallback_build" && plan.fallback_for(mutation.id) }
    expect(fb_mut).not_to be_nil
    fb = plan.fallback_for(fb_mut.id)
    described_class.apply_fallback(fb)
    expect(obj.fallback_build(10)).to eq("sib-13")
    described_class.restore_fallback(fb)
    expect(obj.fallback_build).to eq("sib-8")
  ensure
    $__hurui_m = 0
    Object.send(:remove_const, :HuruiNestOuter) if defined?(HuruiNestOuter)
  end

  it "targets Mod::ClassMethods for ActiveSupport::Concern class_methods blocks" do
    source = <<~RUBY
      module HuruiConcernSample
        module Helper
          VALUE = 10
        end

        module MyConcern
          def self.class_methods(&block)
            mod = const_defined?(:ClassMethods, false) ? const_get(:ClassMethods) : const_set(:ClassMethods, Module.new)
            mod.module_eval(&block)
          end

          def self.included(base)
            base.extend(const_get(:ClassMethods)) if const_defined?(:ClassMethods, false)
          end

          class_methods do
            def compute(x)
              x + Helper::VALUE
            end
          end
        end

        class Host
          include MyConcern
        end
      end
    RUBY

    Kernel.eval(source, TOPLEVEL_BINDING) # rubocop:disable Security/Eval
    index = Hurui::Source::Index.new(source)
    subjects = Hurui::Source::SubjectExtractor.extract("concern.rb", source, source_index: index)
    compute_subj = subjects.find { |subject| subject.method_name == "compute" }
    expect(compute_subj.namespace).to eq("HuruiConcernSample::MyConcern::ClassMethods")

    muts = Hurui::Mutator.generate(compute_subj, source, source_index: index)
    plan = described_class.build(source: source, subjects: [compute_subj], mutations: muts)
    installed = described_class.install!(plan)

    $__hurui_m = 0
    expect(HuruiConcernSample::Host.compute(5)).to eq(15)

    arith = muts.find { |mutation| mutation.operator == :arithmetic_operator }
    expect(installed.schemata?(arith.id)).to be(true)
    $__hurui_m = arith.id
    expect(HuruiConcernSample::Host.compute(5)).to eq(-5)
  ensure
    $__hurui_m = 0
    Object.send(:remove_const, :HuruiConcernSample) if defined?(HuruiConcernSample)
  end

  it "scopes Struct.new / Data.define constant blocks properly and handles duplicate method names without crashing" do
    source = <<~RUBY
      class HuruiStructHolder
        BoxA = Struct.new(:x, :w) do
          def endx
            x + w
          end
        end

        BoxB = Data.define(:x, :w) do
          def endx
            x + w
          end
        end

        def anon_builder
          Struct.new(:v) do
            def ignored_method
              v + 1
            end
          end
        end

        if true
          def conditional_dup
            10 + 1
          end
        else
          def conditional_dup
            20 + 2
          end
        end
      end
    RUBY

    Kernel.eval(source, TOPLEVEL_BINDING) # rubocop:disable Security/Eval
    index = Hurui::Source::Index.new(source)
    subjects = Hurui::Source::SubjectExtractor.extract("structs.rb", source, source_index: index)

    expect(subjects.map(&:name)).to include("HuruiStructHolder::BoxA#endx", "HuruiStructHolder::BoxB#endx")
    expect(subjects.map(&:name)).not_to include("HuruiStructHolder#endx", "HuruiStructHolder#ignored_method")

    counter = [0]
    muts = subjects.flat_map { |subject| Hurui::Mutator.generate(subject, source, source_index: index, id_counter: counter) }

    plan = described_class.build(source: source, subjects: subjects, mutations: muts)
    installed = described_class.install!(plan)

    $__hurui_m = 0
    expect(HuruiStructHolder::BoxA.new(10, 3).endx).to eq(13)
    expect(HuruiStructHolder::BoxB.new(x: 10, w: 3).endx).to eq(13)

    a_mut = muts.find { |mutation| mutation.subject_name == "HuruiStructHolder::BoxA#endx" && mutation.operator == :arithmetic_operator }
    expect(installed.schemata?(a_mut.id)).to be(true)
    $__hurui_m = a_mut.id
    expect(HuruiStructHolder::BoxA.new(10, 3).endx).to eq(7)
    expect(HuruiStructHolder::BoxB.new(x: 10, w: 3).endx).to eq(13)
  ensure
    $__hurui_m = 0
    Object.send(:remove_const, :HuruiStructHolder) if defined?(HuruiStructHolder)
  end

  it "emits a nil-safe method-entry range guard for multi-statement Schemata methods and isolates invalid syntax mutations" do
    source = <<~RUBY
      class HuruiGuardSample
        def multi(x)
          a = x + 1
          b = a * 2
          b - 3
        end
      end
    RUBY

    Object.class_eval(source)
    index = Hurui::Source::Index.new(source)
    subj = Hurui::Source::SubjectExtractor.extract("guard.rb", source, source_index: index).first
    counter = [10]
    muts = Hurui::Mutator.generate(subj, source, source_index: index, id_counter: counter)

    bad_mut = Hurui::Mutation.new(
      id: 9999,
      file_path: "guard.rb",
      subject_name: subj.name,
      operator: :synthetic_bad,
      offset: subj.body_start_offset,
      length: 1,
      replacement: "(((",
      line: 3,
      end_line: 3,
      whole_body: false
    )

    plan = described_class.build(source: source, subjects: [subj], mutations: muts + [bad_mut])
    expect(plan.compiled_methods.length).to eq(1)
    compiled_src = plan.compiled_methods.first.source
    expect(compiled_src).to include("unless $__hurui_m && $__hurui_m >=")
    expect(plan.schemata?(bad_mut.id)).to be(false)
    expect(plan.fallback_for(bad_mut.id)).to be_nil

    installed = described_class.install!(plan)
    obj = HuruiGuardSample.new

    $__hurui_m = 0
    expect(obj.multi(4)).to eq(7)
    $__hurui_m = nil
    expect(obj.multi(4)).to eq(7)
    $__hurui_m = 500
    expect(obj.multi(4)).to eq(7)

    sub_mut = muts.find { |mutation| mutation.operator == :arithmetic_operator && mutation.line == 5 }
    expect(installed.schemata?(sub_mut.id)).to be(true)
    $__hurui_m = sub_mut.id
    expect(obj.multi(4)).to eq(13)

    described_class.uninstall!(plan, installation: installed)
    $__hurui_m = sub_mut.id
    expect(obj.multi(4)).to eq(7)
  ensure
    $__hurui_m = 0
    Object.send(:remove_const, :HuruiGuardSample) if defined?(HuruiGuardSample)
  end

  it "registers fallbacks cleanly when Schemata.install! cannot resolve a target module and retargets pre-existing fallbacks" do
    source = <<~RUBY
      class HuruiUnloadedForInstall
        def calc(val = 1)
          val + 1
        end
      end
    RUBY

    index = Hurui::Source::Index.new(source)
    subj = Hurui::Source::SubjectExtractor.extract("unloaded.rb", source, source_index: index).first
    muts = Hurui::Mutator.generate(subj, source, source_index: index)
    plan = described_class.build(source: source, subjects: [subj], mutations: muts)
    muts_by_id = muts.to_h { |mutation| [mutation.id, mutation] }

    installation = described_class.install!(plan, mutations_by_id: muts_by_id)
    expect(installation.installed_ids).to be_empty
    muts.each do |mutation|
      fb = installation.fallback_for(mutation.id)
      expect(fb).not_to be_nil
      expect(fb.original_def).not_to include("$__hurui_m")
    end
  end
end
