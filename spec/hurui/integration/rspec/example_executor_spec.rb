# frozen_string_literal: true

require "spec_helper"

RSpec.describe Hurui::Integration::Rspec::ExampleExecutor do
  it "re-raises Interrupt, catches SystemStackError, and returns pass/fail tuples cleanly" do
    executor = described_class.new
    fake_group = Class.new

    interrupt_example = Object.new
    interrupt_example.define_singleton_method(:metadata) { {} }
    interrupt_example.define_singleton_method(:execution_result) { nil }
    interrupt_example.define_singleton_method(:run) { |_inst, _rep| raise Interrupt, "ctrl-c" }

    interrupt_entry = Hurui::Integration::Rspec::ExampleEntry.new(
      index: 0, id: "spec[1:1]", example: interrupt_example, group: fake_group,
      spec_file: "spec/demo_spec.rb", has_context_hooks: false
    )
    expect { executor.run_example(interrupt_entry) }.to raise_error(Interrupt)

    stack_example = Object.new
    stack_example.define_singleton_method(:metadata) { {} }
    stack_example.define_singleton_method(:execution_result) { nil }
    stack_example.define_singleton_method(:run) { |_inst, _rep| raise SystemStackError, "stack level too deep" }
    stack_entry = Hurui::Integration::Rspec::ExampleEntry.new(
      index: 1, id: "spec[1:2]", example: stack_example, group: fake_group,
      spec_file: "spec/demo_spec.rb", has_context_hooks: false
    )
    passed, exc = executor.run_example(stack_entry)
    expect(passed).to be(false)
    expect(exc).to be_a(SystemStackError)

    passing_example = Object.new
    passing_example.define_singleton_method(:metadata) { {} }
    passing_example.define_singleton_method(:execution_result) { nil }
    passing_example.define_singleton_method(:exception) { nil }
    passing_example.define_singleton_method(:run) { |_inst, _rep| true }
    passing_entry = Hurui::Integration::Rspec::ExampleEntry.new(
      index: 2, id: "spec[1:3]", example: passing_example, group: fake_group,
      spec_file: "spec/demo_spec.rb", has_context_hooks: false
    )
    ok_flag, ok_err = executor.run_example(passing_entry)
    expect(ok_flag).to be(true)
    expect(ok_err).to be_nil
  end
end
