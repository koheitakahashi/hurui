# frozen_string_literal: true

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
    rescue OptionParser::ParseError, Hurui::Error => e
      @stderr.puts "hurui: #{e.message}"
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
      subjects = Runner.new(config: config, stderr: @stderr).extract_subjects
      if config.json?
        require "json"
        @stdout.puts JSON.pretty_generate(subjects.map { |s|
          { name: s.name, file: s.file_path, start_line: s.start_line, end_line: s.end_line, visibility: s.visibility }
        })
      else
        subjects.each do |s|
          @stdout.puts "#{s.name} (#{s.file_path}:#{s.start_line}-#{s.end_line})"
        end
        @stdout.puts "Total: #{subjects.length} subjects" unless config.quiet?
      end
      0
    end

    def run_mutations
      config = build_config_from_args
      if config.target_files.empty?
        @stderr.puts "hurui: no target files specified (pass files, directories, or --since REF)."
        return 2
      end

      report = with_clean_stdout_if_structured(config) do
        Runner.new(config: config, stderr: @stderr).call
      end
      output_text = build_reporter(config).render(report)

      if config.output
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
      spec_files = []
      exclude_patterns = []

      parser = OptionParser.new do |o|
        o.banner = "Usage: hurui [run|subjects|init|version] [options] [files...]"
        o.separator ""
        o.separator "Line-range targeting: app/models/order.rb:15-30, app/models/order.rb:15"
        o.separator ""
        o.separator "Options:"

        o.on("-c", "--config FILE", "Path to YAML configuration file (default: .hurui.yml)") { |v| opts_hash[:config_file] = v }
        o.on("-j", "--jobs N", Integer, "Parallel Zygote workers (default: auto P-cores)") { |v| opts_hash[:jobs] = v }
        o.on("-t", "--timeout SEC", Float, "Per-mutation timeout in seconds") { |v| opts_hash[:timeout] = v }
        o.on("--timeout-factor K", Float, "Adaptive timeout multiplier (default: 10)") { |v| opts_hash[:timeout_factor] = v }
        o.on("--timeout-floor SEC", Float, "Adaptive timeout floor (default: 10)") { |v| opts_hash[:timeout_floor] = v }
        o.on("--timeout-ceiling SEC", Float, "Adaptive timeout ceiling (default: 60)") { |v| opts_hash[:timeout_ceiling] = v }

        o.on("-f", "--format FMT", "Output format: text, json, html, github") { |v| opts_hash[:format] = v.to_sym }
        o.on("--output FILE", "Write report to FILE instead of stdout") { |v| opts_hash[:output] = v }
        o.on("--min-score FLOAT", Float, "Minimum mutation score (0.0..1.0) to pass") { |v| opts_hash[:min_score] = v }
        o.on("--fail-fast [N]", Integer, "Stop after N surviving mutants (default: 1)") { |v| opts_hash[:fail_fast] = v || 1 }

        o.on("--since REF", "Mutate only lines changed since Git REF (e.g. origin/main)") { |v| opts_hash[:since] = v }
        o.on("--exclude PATTERNS", Array, "Exclude target file globs (comma-separated; repeatable)") { |v| exclude_patterns.concat(v) }
        o.on("--target EXPR", "Filter subjects (Foo#bar, Foo., Foo*, source:glob)") { |v| opts_hash[:target] = v }
        o.on("--spec FILES", Array, "Explicit RSpec files (comma-separated; repeatable)") { |v| spec_files.concat(v) }
        o.on("--spec-dir DIR", "Include all *_spec.rb under DIR") { |v| spec_files << v }
        o.on("--spec-pattern GLOB", "Filter resolved spec files by glob") { |v| opts_hash[:spec_pattern] = v }
        o.on("--fallback-full-suite", "Fall back to all spec/**/*_spec.rb when unresolved") { opts_hash[:fallback_to_full_suite] = true }

        o.on("--profile NAME", "Operator profile: default, light") { |v| opts_hash[:profile] = v.to_sym }
        o.on("--light", "Shortcut for --profile light (smaller, low-noise operator set)") { opts_hash[:profile] = :light }
        o.on("--skip-sites LIST", Array, "Skip noisy sites: logging,debug_output,error_messages,requires") { |v| opts_hash[:skip_sites] = v }
        o.on("--skip-heredoc-literals", "Skip string mutations inside heredocs") { opts_hash[:skip_heredoc_literals] = true }
        o.on("--[no-]skip-uncovered", "Skip uncovered lines without executing specs (default: on)") { |v| opts_hash[:skip_uncovered] = v }
        o.on("--[no-]probe-first", "Run method-body raise probe first to skip untested methods") { |v| opts_hash[:probe_first] = v }
        o.on("--[no-]incremental", "Cache per-method verdicts under .hurui/cache") { |v| opts_hash[:incremental] = v }
        o.on("--[no-]baseline", "Run baseline check before mutating (default: on)") { |v| opts_hash[:baseline] = v }
        o.on("--[no-]stop-on-kill", "Stop testing a mutation on first failing example (default: on)") { |v| opts_hash[:stop_on_kill] = v }

        o.on("--preload FILE", "Preload helper before forking (auto-detects rails_helper/spec_helper)") { |v| opts_hash[:preload] = v }
        o.on("--no-preload", "Disable preload") { opts_hash[:preload] = false }
        o.on("--[no-]copy-worker-databases", "Give each worker an isolated DB clone (SQLite/PostgreSQL/MySQL; default: on)") { |v| opts_hash[:copy_worker_databases] = v }

        o.on("--suggest-tests", "Include RSpec test suggestions for surviving/uncovered mutations") { opts_hash[:suggest_tests] = true }
        o.on("--no-progress", "Disable progress indicator") { opts_hash[:progress] = false }
        o.on("--stdin", "Read target file paths from stdin") { read_stdin = true }
        o.on("-v", "--verbose", "Include killed mutations in JSON output") { opts_hash[:verbose] = true }
        o.on("-q", "--quiet", "Suppress non-error text output") { opts_hash[:quiet] = true }
        o.on("--version", "Show version") do
          @stdout.puts "hurui #{Hurui::VERSION}"
          exit 0
        end
        o.on("-h", "--help", "Show this help") do
          @stdout.puts o
          exit 0
        end
      end

      files = parser.parse(@argv)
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
