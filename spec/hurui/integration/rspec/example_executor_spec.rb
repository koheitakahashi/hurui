# frozen_string_literal: true

require "spec_helper"

RSpec.describe Hurui::Integration::Rspec::ExampleExecutor do
  def with_isolated_group(description = "IsolatedGroup")
    prev_example = RSpec.current_example
    prev_scope = RSpec.current_scope
    group = RSpec::Core::ExampleGroup.describe(description)
    yield group
  ensure
    RSpec.world.example_groups.delete(group) if group
    RSpec.current_example = prev_example
    RSpec.current_scope = prev_scope
  end

  def build_entry(group, example, index: 0, has_context_hooks: false)
    Hurui::Integration::Rspec::ExampleEntry.new(
      index: index,
      id: example.id,
      example: example,
      group: group,
      spec_file: example.file_path,
      has_context_hooks: has_context_hooks
    )
  end

  it "re-raises Interrupt, catches SystemStackError and SystemExit, and returns pass/fail tuples cleanly" do
    executor = described_class.new

    with_isolated_group("ErrorHandling") do |group|
      group.it("raises Interrupt") { raise Interrupt, "ctrl-c" }
      group.it("raises SystemStackError") { raise SystemStackError, "stack level too deep" }
      group.it("raises SystemExit") { raise SystemExit, "mutated exit" }
      group.it("fails expectation") { expect(1).to eq(2) }
      group.it("passes expectation") { expect(1).to eq(1) }

      interrupt_entry = build_entry(group, group.examples[0], index: 0)
      stack_entry = build_entry(group, group.examples[1], index: 1)
      exit_entry = build_entry(group, group.examples[2], index: 2)
      failing_entry = build_entry(group, group.examples[3], index: 3)
      passing_entry = build_entry(group, group.examples[4], index: 4)

      expect { executor.run_example(interrupt_entry) }.to raise_error(Interrupt)

      stack_passed, stack_exc = executor.run_example(stack_entry)
      expect(stack_passed).to be(false)
      expect(stack_exc).to be_a(SystemStackError)

      exit_passed, exit_exc = executor.run_example(exit_entry)
      expect(exit_passed).to be(false)
      expect(exit_exc).to be_a(SystemExit)

      fail_passed, fail_exc = executor.run_example(failing_entry)
      expect(fail_passed).to be(false)
      expect(fail_exc).to be_a(RSpec::Expectations::ExpectationNotMetError)

      ok_flag, ok_err = executor.run_example(passing_entry)
      expect(ok_flag).to be(true)
      expect(ok_err).to be_nil
    end
  end

  it "keeps the original example pristine across repeated runs when hooks or plugins mutate metadata and ivars" do
    executor = described_class.new
    observed_runs = []

    with_isolated_group("RetryAndPluginState") do |group|
      group.it("mutates example state during run", vcr: { cassette_name: "demo" }) do |running_example|
        observed_runs << {
          had_attempts_ivar: running_example.instance_variable_defined?(:@attempts),
          retry_attempts: running_example.metadata[:retry_attempts],
          retry_exceptions: running_example.metadata[:retry_exceptions],
          plugin_marker: running_example.metadata[:plugin_marker],
          vcr: running_example.metadata[:vcr]
        }
        running_example.instance_variable_set(:@attempts, 4)
        running_example.metadata[:retry_attempts] = 3
        running_example.metadata[:retry_exceptions] = [RuntimeError.new("old")]
        running_example.metadata[:plugin_marker] = :dirty
        expect(1).to eq(1)
      end

      original = group.examples.first
      entry = build_entry(group, original)

      2.times do
        passed, err = executor.run_example(entry)
        expect(passed).to be(true)
        expect(err).to be_nil
      end

      expect(observed_runs).to eq(
        [
          {
            had_attempts_ivar: false,
            retry_attempts: nil,
            retry_exceptions: nil,
            plugin_marker: nil,
            vcr: { cassette_name: "demo" }
          },
          {
            had_attempts_ivar: false,
            retry_attempts: nil,
            retry_exceptions: nil,
            plugin_marker: nil,
            vcr: { cassette_name: "demo" }
          }
        ]
      )
      expect(original.exception).to be_nil
      expect(original.execution_result.status).to be_nil
      expect(original.metadata).not_to have_key(:retry_attempts)
      expect(original.metadata).not_to have_key(:retry_exceptions)
      expect(original.metadata).not_to have_key(:plugin_marker)
      expect(original.instance_variable_defined?(:@attempts)).to be(false)
      expect(group.examples).to eq([original])
    end
  end

  it "preserves file_path, location, and full_description on the duplicated example" do
    executor = described_class.new
    observed = nil

    with_isolated_group("MetadataFidelity") do |root_group|
      nested_group = root_group.context("when nested") do
        it("exposes matching metadata") do |running_example|
          observed = {
            file_path: running_example.file_path,
            location: running_example.location,
            full_description: running_example.metadata[:full_description]
          }
          expect(true).to be(true)
        end
      end

      original = nested_group.examples.first
      entry = build_entry(nested_group, original)

      passed, err = executor.run_example(entry)
      expect(passed).to be(true)
      expect(err).to be_nil
      expect(observed).to eq(
        file_path: original.file_path,
        location: original.location,
        full_description: original.metadata[:full_description]
      )
      expect(nested_group.examples).to eq([original])
    end
  end

  it "initializes ancestor groups that override .new before instantiating leaf child groups" do
    executor = described_class.new
    init_receivers = []

    with_isolated_group("ParentGroup") do |parent_group|
      parent_group.define_singleton_method(:new) do |*args|
        init_receivers << self
        super(*args)
      end

      child_group = parent_group.context("ChildGroup") do
        it("runs cleanly") { expect(true).to be(true) }
      end

      entry = build_entry(child_group, child_group.examples.first)
      executor.run_example(entry)
      executor.run_example(entry)

      expect(init_receivers).to eq([parent_group, child_group, child_group])
    end
  end

  it "wraps execution with RSpec.configuration.with_suite_hooks so before(:suite) and after(:suite) run around the block" do
    executor = described_class.new
    isolated_config = RSpec::Core::Configuration.new
    events = []
    isolated_config.before(:suite) { events << :before_suite }
    isolated_config.after(:suite) { events << :after_suite }

    prev_scope = RSpec.current_scope
    allow(RSpec).to receive(:configuration).and_return(isolated_config)

    begin
      result = executor.with_suite_hooks do
        events << :body
        :done
      end
      expect(result).to eq(:done)
      expect(events).to eq(%i[before_suite body after_suite])

      events.clear
      expect do
        executor.with_suite_hooks do
          events << :failing_body
          raise "boom"
        end
      end.to raise_error(RuntimeError, "boom")
      expect(events).to eq(%i[before_suite failing_body after_suite])
    ensure
      RSpec.current_scope = prev_scope
    end
  end
end
