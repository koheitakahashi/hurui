# frozen_string_literal: true

require "fileutils"
require "optparse"

module Hurui
  # Command-line interface for `hurui`.
  # Commands:
  #   hurui run [options] [files...]       (default)
  #   hurui subjects [options] [files...]
  #   hurui init
  #   hurui version
  class CLI
    COMMANDS = %w[run subjects init version].freeze

    def initialize(argv, stdout: $stdout, stderr: $stderr, stdin: $stdin)
      @argv = argv.dup
      @stdout = stdout
      @stderr = stderr
      @stdin = stdin
    end

    def run
      command = extract_command!
      case command
      when "version"  then run_version
      when "init"     then run_init
      when "subjects" then run_subjects
      when "run"      then run_mutations
      else
        @stderr.puts "Unknown command: #{command}"
        2
      end
    rescue OptionParser::ParseError, Hurui::Error => error
      @stderr.puts "hurui: #{error.message}"
      2
    end

    private

    def extract_command!
      if @argv.first && COMMANDS.include?(@argv.first)
        @argv.shift
      elsif @argv.include?("--version")
        @argv.delete("--version")
        "version"
      else
        "run"
      end
    end

    def run_version
      @stdout.puts "hurui #{Hurui::VERSION}"
      0
    end

    def run_init
      show_help = false
      parser = OptionParser.new do |opts|
        opts.banner = "Usage: hurui init [options]"
        opts.on("-h", "--help", "Show this help") { show_help = true }
      end
      parser.parse!(@argv)

      if show_help
        @stdout.puts parser
        return 0
      end

      path = ".hurui.yml"
      if File.exist?(path)
        @stderr.puts "#{path} already exists."
        return 1
      end

      File.write(path, <<~YAML)
        # Hurui mutation testing configuration
        profile: default            # default | light
        format: text                # text | json | html | github
        min_score: 0.0
        skip_uncovered: true
        stop_on_kill: true
        incremental: false
        copy_worker_databases: true
        skip_sites: []              # logging, debug_output, error_messages, requires
        exclude: []                 # e.g. ["app/models/legacy/**/*.rb"]
        spec_mappings: {}
        # Example:
        #   app/models/order.rb:
        #     - spec/models/order_spec.rb
        #     - spec/requests/checkout_spec.rb
      YAML
      @stdout.puts "Created #{path}"
      0
    end

    def run_subjects
      config = build_config_from_args
      return 0 if config == :early_exit

      subjects = Runner.new(config: config, stderr: @stderr).extract_subjects
      if config.json?
        require "json"
        @stdout.puts JSON.pretty_generate(subjects.map { |subject|
          { name: subject.name, file: subject.file_path, start_line: subject.start_line, end_line: subject.end_line, visibility: subject.visibility }
        })
      else
        subjects.each do |subject|
          @stdout.puts "#{subject.name} (#{subject.file_path}:#{subject.start_line}-#{subject.end_line})"
        end
        @stdout.puts "Total: #{subjects.length} subjects" unless config.quiet?
      end
      0
    end

    def run_mutations
      config = build_config_from_args
      return 0 if config == :early_exit

      if config.target_files.empty?
        @stderr.puts "hurui: no target files specified (pass files, directories, or --since REF)."
        return 2
      end

      report = with_clean_stdout_if_structured(config) do
        Runner.new(config: config, stderr: @stderr).call
      end
      output_text = build_reporter(config).render(report)

      if config.output
        FileUtils.mkdir_p(File.dirname(config.output)) unless File.dirname(config.output) == "."
        File.write(config.output, output_text)
        @stdout.puts "Wrote #{config.format} report to #{config.output}" unless config.quiet?
      else
        @stdout.print(output_text) unless config.quiet? && config.text?
      end

      report.passed?(min_score: config.min_score) ? 0 : 1
    end

    def build_reporter(config)
      case config.format
      when :json then Reporter::Json.new(config: config)
      when :html then Reporter::Html.new(config: config)
      when :github then Reporter::Github.new(config: config)
      else Reporter::Text.new(config: config)
      end
    end

    # Prevents third-party loggers (e.g. Sidekiq, Rails, puts) from corrupting
    # machine-readable JSON/HTML output written to stdout.
    def with_clean_stdout_if_structured(config)
      return yield unless !config.text? && config.output.nil? && @stdout == $stdout

      saved = $stdout.dup
      $stdout.reopen(File::NULL, "w")
      begin
        yield
      ensure
        $stdout.reopen(saved)
        saved.close
      end
    end

    def build_config_from_args
      opts_hash = {}
      read_stdin = false
      early_exit = nil
      spec_files = []
      exclude_patterns = []

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: hurui [run|subjects|init|version] [options] [files...]"
        opts.separator ""
        opts.separator "Line-range targeting: app/models/order.rb:15-30, app/models/order.rb:15"
        opts.separator ""
        opts.separator "Options:"

        opts.on("-c", "--config FILE", "Path to YAML configuration file (default: .hurui.yml)") { |value| opts_hash[:config_file] = value }
        opts.on("-j", "--jobs N", Integer, "Parallel Zygote workers (default: auto P-cores)") { |value| opts_hash[:jobs] = value }
        opts.on("-t", "--timeout SEC", Float, "Per-mutation timeout in seconds") { |value| opts_hash[:timeout] = value }
        opts.on("--timeout-factor K", Float, "Adaptive timeout multiplier (default: 10)") { |value| opts_hash[:timeout_factor] = value }
        opts.on("--timeout-floor SEC", Float, "Adaptive timeout floor (default: 10)") { |value| opts_hash[:timeout_floor] = value }
        opts.on("--timeout-ceiling SEC", Float, "Adaptive timeout ceiling (default: 60)") { |value| opts_hash[:timeout_ceiling] = value }

        opts.on("-f", "--format FMT", "Output format: text, json, html, github") { |value| opts_hash[:format] = value.to_sym }
        opts.on("--output FILE", "Write report to FILE instead of stdout") { |value| opts_hash[:output] = value }
        opts.on("--min-score FLOAT", Float, "Minimum mutation score (0.0..1.0) to pass") { |value| opts_hash[:min_score] = value }
        opts.on("--fail-fast [N]", Integer, "Stop after N surviving mutants (default: 1)") { |value| opts_hash[:fail_fast] = value || 1 }

        opts.on("--since REF", "Mutate only lines changed since Git REF (e.g. origin/main)") { |value| opts_hash[:since] = value }
        opts.on("--exclude PATTERNS", Array, "Exclude target file globs (comma-separated; repeatable)") { |value| exclude_patterns.concat(value) }
        opts.on("--target EXPR", "Filter subjects (Foo#bar, Foo., Foo*, source:glob)") { |value| opts_hash[:target] = value }
        opts.on("--spec FILES", Array, "Explicit RSpec files (comma-separated; repeatable)") { |value| spec_files.concat(value) }
        opts.on("--spec-dir DIR", "Include all *_spec.rb under DIR") { |value| spec_files << value }
        opts.on("--spec-pattern GLOB", "Filter resolved spec files by glob") { |value| opts_hash[:spec_pattern] = value }
        opts.on("--fallback-full-suite", "Fall back to all spec/**/*_spec.rb when unresolved") { opts_hash[:fallback_to_full_suite] = true }

        opts.on("--profile NAME", "Operator profile: default, light") { |value| opts_hash[:profile] = value.to_sym }
        opts.on("--light", "Shortcut for --profile light (smaller, low-noise operator set)") { opts_hash[:profile] = :light }
        opts.on("--skip-sites LIST", Array, "Skip noisy sites: logging,debug_output,error_messages,requires") { |value| opts_hash[:skip_sites] = value }
        opts.on("--skip-heredoc-literals", "Skip string mutations inside heredocs") { opts_hash[:skip_heredoc_literals] = true }
        opts.on("--[no-]skip-uncovered", "Skip uncovered lines without executing specs (default: on)") { |value| opts_hash[:skip_uncovered] = value }
        opts.on("--[no-]probe-first", "Run method-body raise probe first to skip untested methods") { |value| opts_hash[:probe_first] = value }
        opts.on("--[no-]incremental", "Cache per-method verdicts under .hurui/cache") { |value| opts_hash[:incremental] = value }
        opts.on("--[no-]baseline", "Run baseline check before mutating (default: on)") { |value| opts_hash[:baseline] = value }
        opts.on("--[no-]stop-on-kill", "Stop testing a mutation on first failing example (default: on)") { |value| opts_hash[:stop_on_kill] = value }

        opts.on("--preload FILE", "Preload helper before forking (auto-detects rails_helper/spec_helper)") { |value| opts_hash[:preload] = value }
        opts.on("--no-preload", "Disable preload") { opts_hash[:preload] = false }
        opts.on("--[no-]copy-worker-databases", "Give each worker an isolated DB clone (SQLite/PostgreSQL/MySQL; default: on)") do |enabled|
          opts_hash[:copy_worker_databases] = enabled
        end

        opts.on("--suggest-tests", "Include RSpec test suggestions for surviving/uncovered mutations") { opts_hash[:suggest_tests] = true }
        opts.on("--no-progress", "Disable progress indicator") { opts_hash[:progress] = false }
        opts.on("--stdin", "Read target file paths from stdin") { read_stdin = true }
        opts.on("-v", "--verbose", "Include killed mutations in JSON output") { opts_hash[:verbose] = true }
        opts.on("-q", "--quiet", "Suppress non-error text output") { opts_hash[:quiet] = true }
        opts.on("--version", "Show version") do
          @stdout.puts "hurui #{Hurui::VERSION}"
          early_exit = :version
        end
        opts.on("-h", "--help", "Show this help") do
          @stdout.puts opts
          early_exit = :help
        end
      end

      files = parser.parse(@argv)
      return :early_exit if early_exit

      if read_stdin
        @stdin.each_line do |line|
          path = line.strip
          files << path unless path.empty?
        end
      end

      opts_hash[:target_files] = files unless files.empty?
      opts_hash[:spec_files] = spec_files unless spec_files.empty?
      opts_hash[:exclude] = exclude_patterns unless exclude_patterns.empty?

      Config.new(**opts_hash)
    end
  end
end
