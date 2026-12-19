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

    exit_example = Object.new
    exit_example.define_singleton_method(:metadata) { {} }
    exit_example.define_singleton_method(:execution_result) { nil }
    exit_example.define_singleton_method(:run) { |_inst, _rep| raise SystemExit, "mutated exit" }
    exit_entry = Hurui::Integration::Rspec::ExampleEntry.new(
      index: 3, id: "spec[1:4]", example: exit_example, group: fake_group,
      spec_file: "spec/demo_spec.rb", has_context_hooks: false
    )
    exit_passed, exit_exc = executor.run_example(exit_entry)
    expect(exit_passed).to be(false)
    expect(exit_exc).to be_a(SystemExit)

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

  it "resets rspec-retry attempts and retry metadata between mutation runs" do
    executor = described_class.new
    fake_group = Class.new
    metadata = { retry_attempts: 3, retry_exceptions: [RuntimeError.new("old")] }
    attempts_seen = nil

    retry_example = Object.new
    retry_example.instance_variable_set(:@attempts, 4)
    retry_example.define_singleton_method(:attempts) { @attempts }
    retry_example.define_singleton_method(:attempts=) { |val| @attempts = val }
    retry_example.define_singleton_method(:metadata) { metadata }
    retry_example.define_singleton_method(:execution_result) { nil }
    retry_example.define_singleton_method(:exception) { nil }
    retry_example.define_singleton_method(:run) do |_inst, _rep|
      attempts_seen = @attempts
      true
    end

    entry = Hurui::Integration::Rspec::ExampleEntry.new(
      index: 0, id: "spec[1:1]", example: retry_example, group: fake_group,
      spec_file: "spec/demo_spec.rb", has_context_hooks: false
    )
    passed, err = executor.run_example(entry)
    expect(passed).to be(true)
    expect(err).to be_nil
    expect(attempts_seen).to eq(0)
    expect(metadata).not_to have_key(:retry_attempts)
    expect(metadata).not_to have_key(:retry_exceptions)
  end

  it "initializes ancestor groups that override .new before instantiating leaf child groups" do
    executor = described_class.new
    init_receivers = []

    parent_group = Class.new do
      define_singleton_method(:new) do |*args|
        init_receivers << self
        super(*args)
      end
    end
    child_group = Class.new(parent_group) do
      define_singleton_method(:parent_groups) { [self, parent_group] }
    end

    example = Object.new
    example.define_singleton_method(:metadata) { {} }
    example.define_singleton_method(:execution_result) { nil }
    example.define_singleton_method(:exception) { nil }
    example.define_singleton_method(:run) { |_inst, _rep| true }

    entry = Hurui::Integration::Rspec::ExampleEntry.new(
      index: 0, id: "spec[1:1]", example: example, group: child_group,
      spec_file: "spec/helper_spec.rb", has_context_hooks: false
    )
    executor.run_example(entry)
    executor.run_example(entry)
    expect(init_receivers).to eq([parent_group, child_group, child_group])
  end
end
