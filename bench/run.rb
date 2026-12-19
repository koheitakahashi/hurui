#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "open3"
require "optparse"
require "rbconfig"
require "tmpdir"

require_relative "workloads/single_model"
require_relative "workloads/multi_service"
require_relative "workloads/activerecord_model"

module HuruiBench
  REPO_ROOT = File.expand_path("..", __dir__)
  HURUI_LIB = File.join(REPO_ROOT, "lib")
  HURUI_EXE = File.join(REPO_ROOT, "exe", "hurui")

  WORKLOAD_REGISTRY = [
    Workloads::SingleModel,
    Workloads::MultiService,
    Workloads::ActiveRecordModel
  ].freeze

  # Parses benchmark CLI flags into an options hash.
  module Options
    def self.parse(argv)
      options = default_options
      parser = build_parser(options)
      parser.parse!(argv)
      apply_quick_mode!(options)
      options
    end

    def self.default_options
      {
        jobs: 4,
        warmup: 1,
        runs: 3,
        workloads: [],
        quick: false,
        compare: false,
        evilution_gemfile: nil,
        mutant_gemfile: nil,
        json_path: nil
      }
    end

    def self.build_parser(options)
      OptionParser.new do |opts|
        opts.banner = "Usage: ruby bench/run.rb [options]"
        opts.on("--quick", "Fast sanity run (single_model, 0 warmup, 1 run)") { options[:quick] = true }
        opts.on("-j", "--jobs N", Integer, "Parallel worker count (default: 4)") { |count| options[:jobs] = count }
        opts.on("--warmup N", Integer, "Warmup runs per case (default: 1)") { |count| options[:warmup] = count }
        opts.on("--runs N", Integer, "Measured runs per case (default: 3)") { |count| options[:runs] = count }
        opts.on("--workload NAME", "Workload id (single_model, multi_service, activerecord; repeatable)") { |name| options[:workloads] << name }
        opts.on("--compare", "Also benchmark evilution and mutant if installed") { options[:compare] = true }
        opts.on("--evilution-gemfile PATH", "Gemfile path for optional evilution comparison") { |path| options[:evilution_gemfile] = File.expand_path(path) }
        opts.on("--mutant-gemfile PATH", "Gemfile path for optional mutant comparison") { |path| options[:mutant_gemfile] = File.expand_path(path) }
        opts.on("--json PATH", "Write JSON benchmark report to PATH") { |path| options[:json_path] = path }
      end
    end

    def self.apply_quick_mode!(options)
      return unless options[:quick]

      options[:warmup] = 0
      options[:runs] = 1
      options[:workloads] = ["single_model"] if options[:workloads].empty?
    end
  end

  # Parses structured or CLI output from hurui, evilution, and mutant.
  module Parsers
    def self.parse(parser_type, stdout, stderr)
      case parser_type
      when :hurui then parse_hurui(stdout)
      when :evilution then parse_evilution(stdout)
      when :mutant then parse_mutant("#{stdout}\n#{stderr}")
      else raise ArgumentError, "Unknown parser: #{parser_type}"
      end
    end

    def self.parse_hurui(stdout)
      summary = JSON.parse(stdout).fetch("summary")
      {
        total: summary["total"],
        killed: summary["killed"],
        survived: summary["survived"],
        score: summary["score"],
        internal_duration: summary["duration"]
      }
    end

    def self.parse_evilution(stdout)
      summary = JSON.parse(stdout).fetch("summary")
      {
        total: summary["total"],
        killed: summary["killed"],
        survived: summary["survived"],
        score: summary["score"],
        internal_duration: summary["duration"]
      }
    end

    def self.parse_mutant(output)
      coverage = output[/^Coverage:\s+([\d.]+)%/, 1]&.to_f
      {
        total: output[/^Mutations:\s+(\d+)/, 1]&.to_i,
        killed: output[/^Kills:\s+(\d+)/, 1]&.to_i,
        survived: output[/^Alive:\s+(\d+)/, 1]&.to_i,
        score: coverage ? (coverage / 100.0).round(4) : nil,
        internal_duration: output[/^Runtime:\s+([\d.]+)s/, 1]&.to_f
      }
    end
  end

  # Runs selected workloads across hurui profiles and optional comparators.
  class Runner
    def initialize(options)
      @options = options
    end

    def call
      selected = select_workloads
      print_header
      report = {
        ruby: RUBY_DESCRIPTION,
        platform: RUBY_PLATFORM,
        jobs: @options[:jobs],
        warmup: @options[:warmup],
        runs: @options[:runs],
        workloads: []
      }

      selected.each do |workload_mod|
        workload_report = run_workload(workload_mod)
        report[:workloads] << workload_report if workload_report
      end

      write_json_report(report) if @options[:json_path]
      report
    end

    private

    def select_workloads
      requested = @options[:workloads]
      return WORKLOAD_REGISTRY if requested.empty? || requested.include?("all")

      WORKLOAD_REGISTRY.select { |mod| requested.include?(mod.metadata[:id]) }.tap do |matched|
        raise ArgumentError, "Unknown workload(s): #{requested.join(", ")}" if matched.empty?
      end
    end

    def print_header
      puts "=== Hurui Reproducible Benchmark Suite ==="
      puts "Ruby: #{RUBY_DESCRIPTION}"
      puts "Jobs: #{@options[:jobs]} | Warmup: #{@options[:warmup]} | Measured runs: #{@options[:runs]}"
    end

    def run_workload(workload_mod)
      meta = workload_mod.metadata
      puts "\n--- #{meta[:name]} (-j #{@options[:jobs]}) ---"

      missing = missing_gems(meta[:requires_gems])
      unless missing.empty?
        puts "  [skipped] Requires optional gem(s): #{missing.join(", ")}"
        return nil
      end

      Dir.mktmpdir("hurui-bench-#{meta[:id]}-") do |workdir|
        workload_mod.write_to(workdir)
        cases = build_cases(meta)
        results = cases.map { |case_spec| execute_case(case_spec, workdir) }
        print_table(results)
        { id: meta[:id], name: meta[:name], results: results }
      end
    end

    def build_cases(meta)
      jobs_arg = @options[:jobs].to_s
      cases = [
        hurui_case("hurui (default)", meta[:hurui_targets], jobs_arg, extra_flags: []),
        hurui_case("hurui (--light)", meta[:hurui_targets], jobs_arg, extra_flags: ["--light"])
      ]
      cases << evilution_case(meta[:evilution_targets], jobs_arg) if comparator_enabled?(:evilution)
      cases << mutant_case(meta[:mutant_args], jobs_arg) if comparator_enabled?(:mutant)
      cases
    end

    def hurui_case(label, targets, jobs_arg, extra_flags:)
      {
        label: label,
        parser: :hurui,
        env: {},
        cmd: [RbConfig.ruby, "-I", HURUI_LIB, HURUI_EXE, "run", *targets, *extra_flags, "-j", jobs_arg, "--no-progress", "--format", "json"]
      }
    end

    def evilution_case(targets, jobs_arg)
      env = @options[:evilution_gemfile] ? { "BUNDLE_GEMFILE" => @options[:evilution_gemfile] } : {}
      prefix = @options[:evilution_gemfile] ? %w[bundle exec evilution] : %w[evilution]
      {
        label: "evilution (preload + coverage)",
        parser: :evilution,
        env: env,
        cmd: [*prefix, "run", *targets, "--preload", "spec/spec_helper.rb", "--example-targeting", "coverage", "-j", jobs_arg, "--no-progress", "--format", "json"]
      }
    end

    def mutant_case(mutant_args, jobs_arg)
      env = @options[:mutant_gemfile] ? { "BUNDLE_GEMFILE" => @options[:mutant_gemfile] } : {}
      prefix = @options[:mutant_gemfile] ? %w[bundle exec mutant] : %w[mutant]
      {
        label: "mutant (opensource)",
        parser: :mutant,
        env: env,
        cmd: [*prefix, "run", "--integration", "rspec", "--usage", "opensource", "-j", jobs_arg, *mutant_args]
      }
    end

    def execute_case(case_spec, workdir)
      wall_times = []
      last_stats = nil
      total_iterations = @options[:warmup] + @options[:runs]

      total_iterations.times do |iteration|
        wall, stats = run_single_iteration(case_spec, workdir)
        tag = iteration < @options[:warmup] ? "warmup" : "run #{iteration - @options[:warmup] + 1}"
        puts format(
          "  %<label>-30s [%<tag>s] wall=%<wall>.3fs total=%<total>d score=%<score>.2f%%",
          label: case_spec[:label], tag: tag, wall: wall, total: stats[:total], score: stats[:score].to_f * 100.0
        )
        next if iteration < @options[:warmup]

        wall_times << wall
        last_stats = stats
      end

      summarize_case(case_spec[:label], wall_times, last_stats)
    end

    def run_single_iteration(case_spec, workdir)
      start_clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      stdout, stderr, _status = Open3.capture3(case_spec[:env], *case_spec[:cmd], chdir: workdir)
      wall = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_clock).round(4)
      stats = Parsers.parse(case_spec[:parser], stdout, stderr)
      raise "Failed to parse stats for #{case_spec[:label]}: #{stderr[0, 400]}" unless stats[:total]&.positive?

      [wall, stats]
    end

    def summarize_case(label, wall_times, last_stats)
      med_wall = median(wall_times).round(4)
      throughput = (last_stats[:total] / med_wall).round(1)
      {
        label: label,
        mutations: last_stats[:total],
        killed: last_stats[:killed],
        survived: last_stats[:survived],
        median_wall_s: med_wall,
        wall_mut_per_sec: throughput,
        score: last_stats[:score]
      }
    end

    def print_table(results)
      puts ""
      puts "| Tool | Mutations | Median Wall | Wall Throughput | Score |"
      puts "| --- | ---: | ---: | ---: | ---: |"
      results.each do |entry|
        puts format(
          "| %<label>s | %<mutations>d | %<wall>.2fs | %<throughput>.0f mut/s | %<score>.2f%% |",
          label: entry[:label],
          mutations: entry[:mutations],
          wall: entry[:median_wall_s],
          throughput: entry[:wall_mut_per_sec],
          score: entry[:score].to_f * 100.0
        )
      end
    end

    def comparator_enabled?(tool)
      gemfile_key = :"#{tool}_gemfile"
      return true if @options[gemfile_key]
      return false unless @options[:compare]

      executable_available?(tool.to_s)
    end

    def executable_available?(command)
      _, _, status = Open3.capture3(command, "--version")
      status.success?
    rescue Errno::ENOENT
      false
    end

    def missing_gems(gem_names)
      gem_names.reject { |gem_name| gem_loadable?(gem_name) }
    end

    def gem_loadable?(require_name)
      require require_name
      true
    rescue LoadError
      false
    end

    def median(values)
      sorted = values.sort
      mid = sorted.length / 2
      sorted.length.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
    end

    def write_json_report(report)
      File.write(@options[:json_path], JSON.pretty_generate(report))
      puts "\nSaved JSON results to #{@options[:json_path]}"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  options = HuruiBench::Options.parse(ARGV)
  HuruiBench::Runner.new(options).call
end
