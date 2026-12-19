# frozen_string_literal: true

require "spec_helper"
require "hurui/rake_task"

RSpec.describe Hurui::RakeTask do
  it "defines a rake task executing hurui in a clean subprocess by default" do
    rake_app = Rake::Application.new
    prev_app = Rake.application
    begin
      Rake.application = rake_app
      described_class.new(:hurui_unit_task) do |task|
        task.options = ["--version"]
      end

      task_obj = rake_app.lookup(:hurui_unit_task)
      expect(task_obj).not_to be_nil
      expect { task_obj.invoke }.to output(/hurui #{Regexp.escape(Hurui::VERSION)}/).to_stdout_from_any_process
    ensure
      Rake.application = prev_app
    end
  end

  it "supports in_process: true and fail_on_error: false" do
    rake_app = Rake::Application.new
    prev_app = Rake.application
    begin
      Rake.application = rake_app
      described_class.new(:hurui_inproc_task) do |task|
        task.in_process = true
        task.options = ["version"]
      end

      task_obj = rake_app.lookup(:hurui_inproc_task)
      expect { task_obj.invoke }.to output(/hurui #{Regexp.escape(Hurui::VERSION)}/).to_stdout

      described_class.new(:hurui_soft_fail_task) do |task|
        task.in_process = true
        task.fail_on_error = false
        task.options = ["unknown_cmd_xyz"]
      end

      soft_task = rake_app.lookup(:hurui_soft_fail_task)
      expect { soft_task.invoke }.to output(/Target file not found/).to_stderr
    ensure
      Rake.application = prev_app
    end
  end
end
