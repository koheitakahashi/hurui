# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "open3"
require "stringio"
require "tmpdir"

RSpec.describe Hurui::Integration::Rspec do
  after { described_class.reset_version_warnings! }

  describe "#check_rspec_version!" do
    it "warns once per unsupported version including pre-releases, stays silent on supported or invalid versions" do
      err_io = StringIO.new
      logger = Hurui::Support::Logger.new(io: err_io)
      runner = described_class.new(Hurui::Config.new, logger: logger)

      %w[3.11.0 4.0.0 4.0.0.pre 4.0.0.rc1].each do |ver|
        err_io.truncate(0)
        err_io.rewind
        stub_const("RSpec::Core::Version::STRING", ver)
        runner.send(:check_rspec_version!)
        expect(err_io.string).to include("Untested rspec-core version #{ver}")

        err_io.truncate(0)
        err_io.rewind
        runner.send(:check_rspec_version!)
        expect(err_io.string).to eq("")
      end

      %w[3.12.0 3.13.2 not-a-version].each do |ver|
        err_io.truncate(0)
        err_io.rewind
        stub_const("RSpec::Core::Version::STRING", ver)
        runner.send(:check_rspec_version!)
        expect(err_io.string).to eq("")
      end
    end
  end

  describe "candidate ordering and survivor confirmation heuristics" do
    it "prioritizes line killers over subject killers and sorts remaining candidates by duration" do
      runner = described_class.new(Hurui::Config.new)
      runner.instance_variable_set(:@example_durations, [0.5, 0.1, 0.3, 0.2])

      expect(runner.send(:order_candidates, [0, 1, 2, 3], "Demo#calc", 10)).to eq([1, 3, 2, 0])

      runner.send(:record_killer, "Demo#calc", 20, 0)
      runner.send(:record_killer, "Demo#calc", 10, 2)
      expect(runner.send(:order_candidates, [0, 1, 2, 3], "Demo#calc", 10)).to eq([2, 0, 1, 3])
    end

    it "requests survivor confirmation for multiline, whole_body, or context-hook mutations when uncovered specs remain" do
      runner = described_class.new(Hurui::Config.new)
      runner.instance_variable_get(:@coverage).import_state!(line_coverage: {}, instrumented_lines: {}, coverage_available: true)

      single_mut = Hurui::Mutation.new(
        id: 1, file_path: "lib/demo.rb", subject_name: "Demo#calc", operator: :arithmetic_operator,
        offset: 0, length: 1, replacement: "-", line: 3, end_line: 3, whole_body: false
      )
      multiline_mut = Hurui::Mutation.new(
        id: 2, file_path: "lib/demo.rb", subject_name: "Demo#calc", operator: :conditional_removal,
        offset: 0, length: 1, replacement: "nil", line: 3, end_line: 5, whole_body: false
      )
      whole_body_mut = Hurui::Mutation.new(
        id: 3, file_path: "lib/demo.rb", subject_name: "Demo#calc", operator: :method_body_nil,
        offset: 0, length: 1, replacement: "nil", line: 3, end_line: 3, whole_body: true
      )

      expect(runner.send(:needs_survivor_confirmation?, single_mut, [0, 1], [0], false)).to be(false)
      expect(runner.send(:needs_survivor_confirmation?, single_mut, [0, 1], [0], true)).to be(true)
      expect(runner.send(:needs_survivor_confirmation?, multiline_mut, [0, 1], [0], false)).to be(true)
      expect(runner.send(:needs_survivor_confirmation?, whole_body_mut, [0, 1], [0], false)).to be(true)
      expect(runner.send(:needs_survivor_confirmation?, multiline_mut, [0], [0], false)).to be(false)
    end
  end

  describe "#run_baseline_isolated failure handling" do
    it "reports baseline failure cleanly when the isolated child crashes or times out" do
      crashing_runner = described_class.new(Hurui::Config.new)
      allow(crashing_runner).to receive(:run_baseline) { exit!(42) }

      expect(crashing_runner.run_baseline_isolated(target_files: [])).to be(false)
      expect(crashing_runner.baseline_failures.first[:error]).to include("exited unexpectedly")

      slow_runner = described_class.new(Hurui::Config.new)
      allow(slow_runner).to receive(:baseline_timeout_sec).and_return(0.1)
      allow(slow_runner).to receive(:run_baseline) do
        sleep(2)
        true
      end

      expect(slow_runner.run_baseline_isolated(target_files: [])).to be(false)
      expect(slow_runner.baseline_failures.first[:error]).to include("Baseline timed out")
    end

    it "returns nil promptly from reap_baseline_status on a non-exiting child and returns Process::Status when exited" do
      runner = described_class.new(Hurui::Config.new)

      fast_pid = Process.fork { exit!(7) }
      fast_status = runner.send(:reap_baseline_status, fast_pid)
      expect(fast_status).to be_a(Process::Status)
      expect(fast_status.exitstatus).to eq(7)

      hanging_pid = Process.fork do
        Process.setpgrp
        sleep(10)
      end
      begin
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        status = runner.send(:reap_baseline_status, hanging_pid, timeout: 0.1)
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        expect(status).to be_nil
        expect(elapsed).to be < 1.0
      ensure
        Hurui::Support::Platform.kill_process_group(hanging_pid)
      end
    end

    it "derives baseline_timeout_sec from config.effective_baseline_timeout, cleans up $LOAD_PATH safely, and preserves custom logger across #prepare" do
      cfg_default = Hurui::Config.new
      expect(described_class.new(cfg_default).send(:baseline_timeout_sec)).to eq(300.0)

      cfg_custom = Hurui::Config.new(timeout: { baseline_seconds: 900.0 })
      expect(described_class.new(cfg_custom).send(:baseline_timeout_sec)).to eq(900.0)

      cfg_scaled = Hurui::Config.new(timeout: { seconds: 60.0 })
      expect(described_class.new(cfg_scaled).send(:baseline_timeout_sec)).to eq(600.0)

      custom_logger = Hurui::Support::Logger.new(io: StringIO.new, debug: true)
      with_logger = described_class.new(cfg_default, logger: custom_logger)
      with_logger.prepare(config: cfg_custom)
      expect(with_logger.instance_variable_get(:@logger)).to equal(custom_logger)

      bare_runner = described_class.new
      expect(bare_runner.instance_variable_get(:@logger)).to be_nil
      bare_runner.prepare(config: cfg_default)
      expect(bare_runner.instance_variable_get(:@logger)).to be_a(Hurui::Support::Logger)

      history = described_class::KillerHistory.new
      expect(history.order([0, 1], "Demo#calc", 10, [0.2, 0.1])).to eq([1, 0])
      expect(history.instance_variable_get(:@line_history)).to be_empty
      expect(history.instance_variable_get(:@subject_history)).to be_empty
      history.record("Demo#calc", 10, 0)
      expect(history.order([0, 1], "Demo#calc", 10, [0.2, 0.1])).to eq([0, 1])
      history.clear
      expect(history.order([0, 1], "Demo#calc", 10, [0.2, 0.1])).to eq([1, 0])

      Dir.mktmpdir do |dir|
        lib_dir = File.join(dir, "lib")
        FileUtils.mkdir_p(lib_dir)
        abs_lib = File.expand_path(lib_dir)

        runner = described_class.new(Hurui::Config.new(root: dir, baseline: false))
        $LOAD_PATH.unshift(abs_lib)
        runner.instance_variable_get(:@added_load_paths) << abs_lib

        expect { runner.cleanup! }.not_to raise_error
        expect($LOAD_PATH).not_to include(abs_lib)
      end
    end
  end

  describe "RSpec feature compatibility and SIGINT handling E2E" do
    let(:exe) { File.expand_path("../../../exe/hurui", __dir__) }

    it "preserves around hooks, rspec-mocks, let!, and pending examples across in-memory Example#run replay" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "lib"))
        FileUtils.mkdir_p(File.join(dir, "spec"))
        File.write(File.join(dir, "spec/spec_helper.rb"), "$LOAD_PATH.unshift(File.expand_path('../lib', __dir__))\n")

        File.write(File.join(dir, "lib/notifier.rb"), <<~RUBY)
          # frozen_string_literal: true

          class Notifier
            def initialize(client)
              @client = client
            end

            def dispatch(amount)
              return :skip if amount <= 0

              @client.deliver(amount * 2)
              :sent
            end
          end
        RUBY

        File.write(File.join(dir, "spec/notifier_spec.rb"), <<~RUBY)
          # frozen_string_literal: true

          require "spec_helper"
          require "notifier"

          RSpec.describe Notifier do
            let(:client) { double("Client") }
            let!(:audit_log) { [] }

            around do |example|
              audit_log << :before
              example.run
              audit_log << :after
            end

            it "skips non-positive amounts without calling client" do
              expect(client).not_to receive(:deliver)
              expect(described_class.new(client).dispatch(0)).to eq(:skip)
              expect(described_class.new(client).dispatch(-3)).to eq(:skip)
              expect(audit_log).to eq([:before])
            end

            it "delivers doubled amount for positive values" do
              expect(client).to receive(:deliver).with(20)
              expect(described_class.new(client).dispatch(10)).to eq(:sent)
              expect(audit_log).to eq([:before])
            end

            it "supports skipped examples without breaking baseline" do
              skip "intentionally skipped example"
            end
          end
        RUBY

        out, err, status = Open3.capture3(
          RbConfig.ruby, exe, "run", "lib/notifier.rb",
          "-j", "2", "--format", "json", "--no-progress",
          chdir: dir
        )

        expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"
        data = JSON.parse(out)
        expect(data["baseline_failed"]).to be(false)
        expect(data.dig("summary", "errors")).to eq(0)
        expect(data.dig("summary", "killed")).to be >= 8
      end
    end

    it "runs before(:suite) and after(:suite) hooks once in the parent process across forked baseline and mutation workers" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "lib"))
        FileUtils.mkdir_p(File.join(dir, "spec"))
        hook_log = File.join(dir, "suite_hooks.log")

        File.write(File.join(dir, "spec/spec_helper.rb"), <<~RUBY)
          # frozen_string_literal: true

          $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

          RSpec.configure do |config|
            config.before(:suite) do
              $suite_seed = 40
              File.open(#{hook_log.inspect}, "a") { |io| io.puts("before:\#{Process.pid}") }
            end

            config.after(:suite) do
              File.open(#{hook_log.inspect}, "a") { |io| io.puts("after:\#{Process.pid}") }
            end
          end
        RUBY

        File.write(File.join(dir, "lib/adder.rb"), <<~RUBY)
          # frozen_string_literal: true

          class Adder
            def add(val)
              val + 2
            end
          end
        RUBY

        File.write(File.join(dir, "spec/adder_spec.rb"), <<~RUBY)
          # frozen_string_literal: true

          require "spec_helper"
          require "adder"

          RSpec.describe Adder do
            it "uses state prepared in before(:suite)" do
              expect(described_class.new.add($suite_seed)).to eq(42)
            end
          end
        RUBY

        out, err, status = Open3.capture3(
          RbConfig.ruby, exe, "run", "lib/adder.rb",
          "-j", "2", "--format", "json", "--no-progress",
          chdir: dir
        )

        expect(status.exitstatus).to eq(0), "stderr: #{err}\nstdout: #{out}"
        data = JSON.parse(out)
        expect(data["baseline_failed"]).to be(false)
        expect(data.dig("summary", "killed")).to be >= 1

        lines = File.readlines(hook_log, chomp: true)
        expect(lines.length).to eq(2)
        expect(lines[0]).to start_with("before:")
        expect(lines[1]).to start_with("after:")
        expect(lines[0].split(":").last).to eq(lines[1].split(":").last)
      end
    end

    it "runs after(:suite) once in the parent process even when baseline fails" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "lib"))
        FileUtils.mkdir_p(File.join(dir, "spec"))
        hook_log = File.join(dir, "suite_hooks.log")

        File.write(File.join(dir, "spec/spec_helper.rb"), <<~RUBY)
          # frozen_string_literal: true

          $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

          RSpec.configure do |config|
            config.before(:suite) do
              File.open(#{hook_log.inspect}, "a") { |io| io.puts("before:\#{Process.pid}") }
            end

            config.after(:suite) do
              File.open(#{hook_log.inspect}, "a") { |io| io.puts("after:\#{Process.pid}") }
            end
          end
        RUBY

        File.write(File.join(dir, "lib/adder.rb"), "class Adder\n  def add(val)\n    val + 2\n  end\nend\n")
        File.write(File.join(dir, "spec/adder_spec.rb"), <<~RUBY)
          require "spec_helper"
          require "adder"

          RSpec.describe Adder do
            it "fails in baseline" do
              expect(described_class.new.add(1)).to eq(999)
            end
          end
        RUBY

        out, err, status = Open3.capture3(
          RbConfig.ruby, exe, "run", "lib/adder.rb",
          "-j", "1", "--format", "json", "--no-progress",
          chdir: dir
        )

        expect(status.exitstatus).not_to eq(0), "stderr: #{err}\nstdout: #{out}"
        data = JSON.parse(out)
        expect(data["baseline_failed"]).to be(true)

        lines = File.readlines(hook_log, chomp: true)
        expect(lines.length).to eq(2)
        expect(lines[0]).to start_with("before:")
        expect(lines[1]).to start_with("after:")
        expect(lines[0].split(":").last).to eq(lines[1].split(":").last)
      end
    end

    it "exits 130 cleanly on SIGINT without leaving lingering worker processes" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "lib"))
        FileUtils.mkdir_p(File.join(dir, "spec"))
        File.write(File.join(dir, "spec/spec_helper.rb"), "$LOAD_PATH.unshift(File.expand_path('../lib', __dir__))\n")

        File.write(File.join(dir, "lib/slow_job.rb"), <<~RUBY)
          class SlowJob
            def work(val)
              val + 1
            end
          end
        RUBY

        File.write(File.join(dir, "spec/slow_job_spec.rb"), <<~RUBY)
          require "spec_helper"
          require "slow_job"
          RSpec.describe SlowJob do
            it "works slowly during worker mutation execution" do
              if $__hurui_m && $__hurui_m != 0
                pid_file = ENV.fetch("HURUI_WORKER_PID_FILE")
                tmp_path = "\#{pid_file}.\#{Process.pid}.tmp"
                File.write(tmp_path, Process.pid.to_s)
                File.rename(tmp_path, pid_file)
                sleep(5)
              end
              expect(described_class.new.work(1)).to eq(2)
            end
          end
        RUBY

        worker_pid_file = File.join(dir, "worker.pid")
        env = { "HURUI_WORKER_PID_FILE" => worker_pid_file }

        Open3.popen3(env, RbConfig.ruby, exe, "run", "lib/slow_job.rb", "-j", "2", "--no-progress", chdir: dir) do |stdin, stdout, stderr, wait_thr|
          stdin.close
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10.0
          sleep(0.05) until File.exist?(worker_pid_file) || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          expect(File.exist?(worker_pid_file)).to be(true), "worker did not start within 10s"
          worker_pid = Integer(File.read(worker_pid_file).strip)

          Process.kill("INT", wait_thr.pid)
          status = wait_thr.value
          stdout.read
          stderr.read

          expect(status.exitstatus).to eq(130)
          expect { Process.kill(0, worker_pid) }.to raise_error(Errno::ESRCH)
        end
      end
    end

    it "formats signal-terminated baseline failures with a macOS SIGABRT fork-safety hint when applicable" do
      runner = described_class.new(Hurui::Config.new)
      sigkill_status = Struct.new(:termsig).new(Signal.list["KILL"])
      expect(runner.send(:baseline_exit_error_message, sigkill_status)).to include("signal #{Signal.list["KILL"]}")
      expect(runner.send(:baseline_exit_error_message, nil)).to eq("Baseline child process exited unexpectedly")

      if RUBY_PLATFORM.include?("darwin")
        sigabrt_status = Struct.new(:termsig).new(Signal.list["ABRT"])
        expect(runner.send(:baseline_exit_error_message, sigabrt_status)).to include("OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES")
      end
    end
  end
end
