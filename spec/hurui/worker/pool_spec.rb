# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Hurui::Worker::Pool do
  def build_mutation(id, subject_name: "Demo#calc", file_path: "lib/demo.rb")
    Hurui::Mutation.new(
      id: id,
      file_path: file_path,
      subject_name: subject_name,
      operator: :arithmetic_operator,
      offset: 0,
      length: 1,
      replacement: "-",
      line: 3,
      end_line: 3,
      whole_body: false
    )
  end

  def noop_isolation
    iso = Object.new
    iso.define_singleton_method(:prepare_workers) { |**| nil }
    iso.define_singleton_method(:before_fork) { |**| nil }
    iso.define_singleton_method(:after_fork) { |**| nil }
    iso.define_singleton_method(:cleanup) { |_plan, **| nil }
    iso.define_singleton_method(:transient_error?) { |_exc| false }
    iso
  end

  it "recovers from worker crashes by splitting multi-item batches, retrying once, and marking persistent crashes as :error" do
    Dir.mktmpdir do |dir|
      runs_log = File.join(dir, "crash_runs.log")
      muts = (1..4).map { |id| build_mutation(id) }

      crashing_integration = Class.new(Hurui::Integration::Base) do
        def initialize(runs_log)
          super()
          @runs_log = runs_log
        end

        def example_durations = [0.001]

        def run_mutation(mutation, **)
          File.open(@runs_log, "a") { |file| file.puts(mutation.id) }
          exit!(99) if mutation.id == 2
          Hurui::Integration::MutationOutcome.new(status: :killed, killing_test: "spec/demo_spec.rb[1:1]", examples_run: 1, duration: 0.001)
        end
      end.new(runs_log)

      installation = Hurui::Schemata::Installation.new(
        installed_ids: muts.to_h { |mut| [mut.id, true] },
        fallbacks: {}
      )
      cfg = Hurui::Config.new(jobs: 1)
      pool = described_class.new(
        config: cfg,
        integration: crashing_integration,
        installation: installation,
        mutations_by_id: muts.to_h { |mut| [mut.id, mut] },
        spec_files_by_source: { "lib/demo.rb" => ["spec/demo_spec.rb"] },
        timeout_sec: 2.0,
        isolation: noop_isolation
      )

      results = pool.execute(muts)
      by_id = results.to_h { |res| [res.mutation.id, res] }
      expect(by_id[1].status).to eq(:killed)
      expect(by_id[3].status).to eq(:killed)
      expect(by_id[4].status).to eq(:killed)
      expect(by_id[2].status).to eq(:error)
      expect(by_id[2].error_message).to include("Worker crashed")

      recorded_ids = File.readlines(runs_log, chomp: true).map(&:to_i)
      expect(recorded_ids.count(1)).to eq(2)
      expect(recorded_ids.count(2)).to eq(3)
    end
  end

  it "respawns and retries workers on :transient_error across multi-item batches, requeuing remaining batch items" do
    Dir.mktmpdir do |dir|
      marker_one = File.join(dir, "attempt_1")
      marker_two = File.join(dir, "attempt_2")
      muts = (1..4).map { |id| build_mutation(id) }

      transient_integration = Class.new(Hurui::Integration::Base) do
        def initialize(marker_one, marker_two)
          super()
          @marker_one = marker_one
          @marker_two = marker_two
        end

        def example_durations = [0.001]

        def run_mutation(mutation, **)
          case mutation.id
          when 1
            if File.exist?(@marker_one)
              Hurui::Integration::MutationOutcome.new(status: :killed, killing_test: "spec/demo_spec.rb[1:1]", examples_run: 1, duration: 0.001)
            else
              File.write(@marker_one, "1")
              Hurui::Integration::MutationOutcome.new(status: :transient_error, error_message: "SQLite3::BusyException: locked", duration: 0.001)
            end
          when 2
            prev_log = File.exist?(@marker_two) ? File.read(@marker_two) : ""
            File.write(@marker_two, "#{prev_log}x")
            Hurui::Integration::MutationOutcome.new(status: :transient_error, error_message: "ActiveRecord::Deadlocked: deadlock", duration: 0.001)
          else
            Hurui::Integration::MutationOutcome.new(status: :killed, killing_test: "spec/demo_spec.rb[1:1]", examples_run: 1, duration: 0.001)
          end
        end
      end.new(marker_one, marker_two)

      installation = Hurui::Schemata::Installation.new(
        installed_ids: muts.to_h { |mut| [mut.id, true] },
        fallbacks: {}
      )
      pool = described_class.new(
        config: Hurui::Config.new(jobs: 1),
        integration: transient_integration,
        installation: installation,
        mutations_by_id: muts.to_h { |mut| [mut.id, mut] },
        spec_files_by_source: { "lib/demo.rb" => ["spec/demo_spec.rb"] },
        timeout_sec: 2.0,
        isolation: noop_isolation
      )

      results = pool.execute(muts)
      by_id = results.to_h { |res| [res.mutation.id, res] }
      expect(by_id[1].status).to eq(:killed)
      expect(by_id[2].status).to eq(:error)
      expect(by_id[2].error_message).to include("ActiveRecord::Deadlocked")
      expect(by_id[3].status).to eq(:killed)
      expect(by_id[4].status).to eq(:killed)
      expect(File.read(marker_two)).to eq("xx")
    end
  end

  it "executes fallback mutations inside workers and reports :error when a mutation has neither Schemata nor fallback" do
    source = <<~RUBY
      class HuruiPoolFallbackDemo
        def calc(val = 10)
          val + 1
        end
      end
    RUBY

    Object.class_eval(source)
    index = Hurui::Source::Index.new(source)
    subj = Hurui::Source::SubjectExtractor.extract("lib/fallback_demo.rb", source, source_index: index).first
    muts = Hurui::Mutator.generate(subj, source, source_index: index, id_counter: [0])
    default_mut = muts.find { |mut| mut.operator == :default_arg_nil }
    orphan_mut = build_mutation(999, subject_name: "Missing#noop", file_path: "lib/fallback_demo.rb")

    plan = Hurui::Schemata.build(source: source, subjects: [subj], mutations: [default_mut])
    installed = Hurui::Schemata.install!(plan)

    verifier_integration = Class.new(Hurui::Integration::Base) do
      def example_durations = [0.001]

      def run_mutation(mutation, schemata_active:, **)
        if mutation.operator == :default_arg_nil
          raise "expected fallback mode" if schemata_active

          begin
            HuruiPoolFallbackDemo.new.calc
            Hurui::Integration::MutationOutcome.new(status: :survived, examples_run: 1, duration: 0.001)
          rescue NoMethodError
            Hurui::Integration::MutationOutcome.new(status: :killed, killing_test: "fallback_check", examples_run: 1, duration: 0.001)
          end
        else
          Hurui::Integration::MutationOutcome.new(status: :survived, examples_run: 1, duration: 0.001)
        end
      end
    end.new

    target_muts = [default_mut, orphan_mut]
    pool = described_class.new(
      config: Hurui::Config.new(jobs: 1),
      integration: verifier_integration,
      installation: installed,
      mutations_by_id: target_muts.to_h { |mut| [mut.id, mut] },
      spec_files_by_source: { "lib/fallback_demo.rb" => ["spec/fallback_demo_spec.rb"] },
      timeout_sec: 2.0,
      isolation: noop_isolation
    )

    results = pool.execute(target_muts)
    by_id = results.to_h { |res| [res.mutation.id, res] }
    expect(by_id[default_mut.id].status).to eq(:killed)
    expect(by_id[orphan_mut.id].status).to eq(:error)
    expect(by_id[orphan_mut.id].error_message).to include("neither Schemata nor fallback plan")
    expect(HuruiPoolFallbackDemo.new.calc).to eq(11)
  ensure
    Object.send(:remove_const, :HuruiPoolFallbackDemo) if defined?(HuruiPoolFallbackDemo)
  end

  it "stops dispatching remaining mutations once fail_fast limit is reached" do
    muts = (1..5).map { |id| build_mutation(id) }
    surviving_integration = Class.new(Hurui::Integration::Base) do
      def example_durations = [0.001]

      def run_mutation(_mutation, **)
        Hurui::Integration::MutationOutcome.new(status: :survived, examples_run: 1, duration: 0.001)
      end
    end.new

    installation = Hurui::Schemata::Installation.new(
      installed_ids: muts.to_h { |mut| [mut.id, true] },
      fallbacks: {}
    )
    pool = described_class.new(
      config: Hurui::Config.new(jobs: 1, fail_fast: 2),
      integration: surviving_integration,
      installation: installation,
      mutations_by_id: muts.to_h { |mut| [mut.id, mut] },
      spec_files_by_source: { "lib/demo.rb" => ["spec/demo_spec.rb"] },
      timeout_sec: 2.0,
      isolation: noop_isolation
    )

    results = pool.execute(muts)
    expect(pool.fail_fast_triggered?).to be(true)
    expect(results.length).to eq(2)
  end

  it "still kills the worker process group in close_and_kill_worker when pipe close raises IOError" do
    pool = described_class.new(
      config: Hurui::Config.new(jobs: 1),
      integration: Hurui::Integration::Base.new,
      installation: Hurui::Schemata::Installation.new(installed_ids: {}, fallbacks: {}),
      mutations_by_id: {},
      spec_files_by_source: {},
      timeout_sec: 1.0,
      isolation: noop_isolation
    )

    broken_io = Object.new
    broken_io.define_singleton_method(:closed?) { false }
    broken_io.define_singleton_method(:close) { raise IOError, "closed stream" }
    worker = described_class::WorkerSlot.new(slot: 0, pid: 99_999, to_worker: broken_io, from_worker: broken_io, busy: true)

    killed_pids = []
    allow(pool).to receive(:kill_process_group) { |pid| killed_pids << pid }

    pool.send(:close_and_kill_worker, worker)
    expect(killed_pids).to eq([99_999])
  end

  it "pins poisoned-worker retries to the freshly respawned worker slot so dirty siblings cannot hijack retries" do
    pool = described_class.new(
      config: Hurui::Config.new(jobs: 2),
      integration: Hurui::Integration::Base.new,
      installation: Hurui::Schemata::Installation.new(installed_ids: {}, fallbacks: {}),
      mutations_by_id: {},
      spec_files_by_source: {},
      timeout_sec: 1.0,
      isolation: noop_isolation
    )

    queue = [
      described_class::QueueItem.new(mut_id: 10, retries: 0, isolated: true, pinned_slot: 1, respawn_after: false),
      described_class::QueueItem.new(mut_id: 11, retries: 1, isolated: false, pinned_slot: nil, respawn_after: false)
    ]
    slot_zero_batch = pool.send(:dequeue_batch, queue, 4, 2, 0)
    expect(slot_zero_batch.map(&:mut_id)).to eq([11])
    expect(queue.map(&:mut_id)).to eq([10])

    slot_one_batch = pool.send(:dequeue_batch, queue, 4, 2, 1)
    expect(slot_one_batch.map(&:mut_id)).to eq([10])
    expect(queue).to be_empty
  end

  it "retries on a respawned worker when dispatch hits Errno::EPIPE on -j 1 and marks persistent EPIPE as :error" do
    muts = [build_mutation(1), build_mutation(2)]
    ok_integration = Class.new(Hurui::Integration::Base) do
      def example_durations = [0.001]

      def run_mutation(_mutation, **)
        Hurui::Integration::MutationOutcome.new(status: :killed, killing_test: "spec/demo_spec.rb[1:1]", examples_run: 1, duration: 0.001)
      end
    end.new

    installation = Hurui::Schemata::Installation.new(
      installed_ids: muts.to_h { |mut| [mut.id, true] },
      fallbacks: {}
    )
    pool = described_class.new(
      config: Hurui::Config.new(jobs: 1),
      integration: ok_integration,
      installation: installation,
      mutations_by_id: muts.to_h { |mut| [mut.id, mut] },
      spec_files_by_source: { "lib/demo.rb" => ["spec/demo_spec.rb"] },
      timeout_sec: 2.0,
      isolation: noop_isolation
    )

    parent_pid = Process.pid
    write_attempts = 0
    allow(Hurui::Worker::IPC).to receive(:write_frame).and_wrap_original do |orig, io, payload|
      if Process.pid == parent_pid
        write_attempts += 1
        raise Errno::EPIPE, "broken pipe" if write_attempts == 1
      end

      orig.call(io, payload)
    end

    results = pool.execute(muts)
    expect(results.map { |res| [res.mutation.id, res.status] }).to eq([[1, :killed], [2, :killed]])
    expect(write_attempts).to be >= 3

    persistent_pool = described_class.new(
      config: Hurui::Config.new(jobs: 1),
      integration: ok_integration,
      installation: installation,
      mutations_by_id: { 1 => muts.first },
      spec_files_by_source: { "lib/demo.rb" => ["spec/demo_spec.rb"] },
      timeout_sec: 2.0,
      isolation: noop_isolation
    )

    allow(Hurui::Worker::IPC).to receive(:write_frame).and_wrap_original do |orig, io, payload|
      raise Errno::EPIPE, "broken pipe" if Process.pid == parent_pid

      orig.call(io, payload)
    end
    error_results = persistent_pool.execute([muts.first])
    expect(error_results.length).to eq(1)
    expect(error_results.first.status).to eq(:error)
    expect(error_results.first.error_message).to include("Errno::EPIPE")
  end

  it "runs a freshly spawned worker's first mutation without probe_on_kill so poisoned retries resolve as :killed" do
    muts = [build_mutation(1), build_mutation(2)]
    non_idempotent_integration = Class.new(Hurui::Integration::Base) do
      def example_durations = [0.001]

      def run_mutation(mutation, probe_on_kill: true, **)
        if mutation.id == 2 && probe_on_kill
          Hurui::Integration::MutationOutcome.new(status: :poisoned, error_message: "Worker state poisoned", duration: 0.001)
        else
          Hurui::Integration::MutationOutcome.new(status: :killed, killing_test: "spec/demo_spec.rb[1:1]", examples_run: 1, duration: 0.001)
        end
      end
    end.new

    installation = Hurui::Schemata::Installation.new(installed_ids: { 1 => true, 2 => true }, fallbacks: {})
    pool = described_class.new(
      config: Hurui::Config.new(jobs: 1),
      integration: non_idempotent_integration,
      installation: installation,
      mutations_by_id: muts.to_h { |mut| [mut.id, mut] },
      spec_files_by_source: { "lib/demo.rb" => ["spec/demo_spec.rb"] },
      timeout_sec: 2.0,
      isolation: noop_isolation
    )

    results = pool.execute(muts)
    expect(results.map(&:status)).to eq(%i[killed killed])
  end

  describe Hurui::Support::Platform do
    it "raises UnsupportedPlatformError when Process.fork is unavailable" do
      allow(Process).to receive(:respond_to?).with(:fork).and_return(false)
      expect { described_class.ensure_fork_supported! }.to raise_error(Hurui::UnsupportedPlatformError, /POSIX Process\.fork/)
    end
  end
end
