# frozen_string_literal: true

require "fileutils"
require "optparse"

module Hurui
  # Command-line interface for `hurui`.
  #
  # Commands:
  #   hurui run [options] [files...]       (default)
  #   hurui subjects [options] [files...]
  #   hurui init [--force] [--output FILE]
  #   hurui cache clear [--cache-dir DIR]
  #   hurui version
  #   hurui help
  #
  # Exit codes:
  #   0   - Passed (or command succeeded)
  #   1   - Failed (mutation score below min_score, baseline failed, fail-fast triggered, or execution errors)
  #   2   - Usage, CLI option, configuration, or environment error
  #   130 - Interrupted (SIGINT)
  #
  # @api public
  class CLI
    COMMANDS = %w[run subjects init cache version help].freeze

    def initialize(argv, stdout: $stdout, stderr: $stderr, stdin: $stdin)
      @argv = argv.dup
      @stdout = stdout
      @stderr = stderr
      @stdin = stdin
      @debug_requested = @argv.include?("--debug")
    end

    def run
      command = extract_command!
      dispatch_command(command)
    rescue Interrupt
      @stderr.puts "\nhurui: interrupted."
      130
    rescue OptionParser::ParseError, Hurui::Error => error
      @stderr.puts "hurui: #{error.message}"
      @stderr.puts error.backtrace.join("\n") if @debug_requested && error.backtrace
      2
    rescue SystemCallError => error
      @stderr.puts "hurui: I/O error: #{error.message}"
      @stderr.puts error.backtrace.join("\n") if @debug_requested && error.backtrace
      2
    end

    private

    def dispatch_command(command)
      case command
      when "version"  then run_version
      when "help"     then run_help
      when "init"     then run_init
      when "cache"    then run_cache
      when "subjects" then run_subjects
      when "run"      then run_mutations
      else
        @stderr.puts "Unknown command: #{command}"
        2
      end
    end

    def extract_command!
      first = @argv.first
      if first && COMMANDS.include?(first)
        @argv.shift
      elsif %w[--version -V].include?(first)
        @argv.shift
        "version"
      elsif %w[--help -h].include?(first)
        @argv.shift
        "help"
      else
        "run"
      end
    end

    def run_version
      @stdout.puts "hurui #{Hurui::VERSION}"
      0
    end

    def run_help
      @stdout.puts build_run_parser({}, [], [], [], [], [], [])
      0
    end

    def run_init
      path = ".hurui.yml"
      force = false
      show_help = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: hurui init [options]"
        opts.on("-f", "--force", "Overwrite existing configuration file") { force = true }
        opts.on("-o", "--output FILE", "Destination config file path (default: .hurui.yml)") { |val| path = val }
        opts.on("-h", "--help", "Show this help") { show_help = true }
      end
      parser.parse!(@argv)

      if show_help
        @stdout.puts parser
        return 0
      end

      unless @argv.empty?
        @stderr.puts "hurui: unexpected argument(s) for init: #{@argv.join(" ")}"
        return 2
      end

      if File.exist?(path) && !force
        @stderr.puts "#{path} already exists (pass --force to overwrite)."
        return 2
      end

      FileUtils.mkdir_p(File.dirname(path)) unless File.dirname(path) == "."
      File.write(path, starter_config_yaml)
      @stdout.puts "Created #{path}"
      0
    end

    def run_cache
      sub = @argv.shift
      if sub.nil? || sub == "-h" || sub == "--help"
        @stdout.puts "Usage: hurui cache clear [--cache-dir DIR] [-c FILE]"
        return sub ? 0 : 2
      end

      unless sub == "clear"
        @stderr.puts "hurui: unknown cache subcommand '#{sub}' (expected: clear)"
        return 2
      end

      cache_opts = {}
      show_help = false
      parser = OptionParser.new do |opts|
        opts.banner = "Usage: hurui cache clear [options]"
        opts.on("-c", "--config FILE", "Path to YAML configuration file") { |val| cache_opts[:config_file] = val }
        opts.on("--cache-dir DIR", "Cache directory to clear") { |val| cache_opts[:cache_dir] = val }
        opts.on("-h", "--help", "Show this help") { show_help = true }
      end
      parser.parse!(@argv)

      if show_help
        @stdout.puts parser
        return 0
      end

      config = Config.load(**cache_opts)
      removed = Cache.new(dir: config.cache_dir, config: config).clear!
      @stdout.puts "Cleared #{removed} cached file(s) from #{config.cache_dir}"
      0
    end

    def run_subjects
      config, _targets_specified = parse_run_config(banner: "Usage: hurui subjects [options] [files...]")
      return 0 if config == :early_exit

      raise ConfigurationError, "Unsupported format '#{config.format}' for `subjects` command. Expected one of: text, json" unless %i[text json].include?(config.format)

      subjects = Runner.new(config: config, stderr: @stderr).extract_subjects
      if config.json?
        require "json"
        @stdout.puts JSON.pretty_generate(subjects.map { |subj|
          { name: subj.name, file: subj.file_path, start_line: subj.start_line, end_line: subj.end_line, visibility: subj.visibility }
        })
      else
        subjects.each { |subj| @stdout.puts "#{subj.name} (#{subj.file_path}:#{subj.start_line}-#{subj.end_line})" }
        @stdout.puts "Total: #{subjects.length} subjects" unless config.quiet?
      end
      0
    end

    def run_mutations
      config, targets_specified = parse_run_config(banner: "Usage: hurui [run|subjects|init|cache|version|help] [options] [files...]")
      return 0 if config == :early_exit

      if config.target_files.empty? && !targets_specified && config.since.nil?
        @stderr.puts "hurui: no target files specified (pass files, directories, or --since REF)."
        return 2
      end

      reporter = Reporter.fetch(config.format, config: config)
      report = with_clean_stdout_if_structured(config, reporter) do
        Runner.new(config: config, stderr: @stderr).call
      end

      write_report(config, report, reporter: reporter)
      report.passed? ? 0 : 1
    end

    def write_report(config, report, reporter: nil)
      reporter ||= Reporter.fetch(config.format, config: config)
      if config.output
        output_path = config.resolve_in_root(config.output)
        output_text = render_report(reporter, report, io: nil)
        FileUtils.mkdir_p(File.dirname(output_path)) unless File.dirname(output_path) == "."
        File.write(output_path, output_text)
        @stdout.puts "Wrote #{config.format} report to #{config.output}" unless config.quiet?
      else
        return if config.quiet? && reporter.quiet_suppressible?

        output_text = render_report(reporter, report, io: @stdout)
        @stdout.print(output_text)
      end
    end

    def render_report(reporter, report, io:)
      render_method = reporter.method(:render)
      accepts_io = render_method.parameters.any? { |kind, name| kind == :keyrest || (name == :io && %i[key keyreq].include?(kind)) }
      accepts_io ? reporter.render(report, io: io) : reporter.render(report)
    end

    def with_clean_stdout_if_structured(config, reporter)
      return yield unless reporter.structured? && config.output.nil? && @stdout == $stdout

      saved = $stdout.dup
      $stdout.reopen(File::NULL, "w")
      begin
        yield
      ensure
        $stdout.reopen(saved)
        saved.close
      end
    end

    def parse_run_config(banner:)
      opts_hash = {}
      flags = { read_stdin: false, early_exit: nil }
      spec_files = []
      exclude_patterns = []
      skip_sites = []
      targets = []
      enable_ops = []
      disable_ops = []
      requires = []

      parser = build_run_parser(opts_hash, spec_files, exclude_patterns, skip_sites, targets, enable_ops, disable_ops, flags, requires: requires, banner: banner)
      files = parser.parse(@argv)

      return handle_early_exit(flags[:early_exit], parser) if flags[:early_exit]

      read_stdin_files(files) if flags[:read_stdin]
      apply_array_opts!(opts_hash, files, spec_files, exclude_patterns, skip_sites, targets, enable_ops, disable_ops, requires)
      targets_specified = !files.empty? || !opts_hash[:since].nil?
      [Config.load(**opts_hash), targets_specified]
    end

    def handle_early_exit(kind, parser)
      if kind == :version
        @stdout.puts "hurui #{Hurui::VERSION}"
      else
        @stdout.puts parser
      end
      :early_exit
    end

    def read_stdin_files(files)
      @stdin.each_line do |line|
        path = line.strip
        files << path unless path.empty?
      end
    end

    def apply_array_opts!(opts_hash, files, spec_files, exclude_patterns, skip_sites, targets, enable_ops, disable_ops, requires)
      opts_hash[:target_files] = files unless files.empty?
      opts_hash[:spec_files] = spec_files unless spec_files.empty?
      opts_hash[:exclude] = exclude_patterns unless exclude_patterns.empty?
      opts_hash[:skip_sites] = skip_sites unless skip_sites.empty?
      opts_hash[:targets] = targets unless targets.empty?
      opts_hash[:enable_operators] = enable_ops unless enable_ops.empty?
      opts_hash[:disable_operators] = disable_ops unless disable_ops.empty?
      opts_hash[:require] = requires unless requires.empty?
    end

    def build_run_parser(opts_hash, spec_files, exclude_patterns, skip_sites, targets, enable_ops, disable_ops = [], flags = {}, requires: [], banner: nil)
      OptionParser.new do |opts|
        opts.banner = banner || "Usage: hurui [run|subjects|init|cache|version|help] [options] [files...]"
        opts.separator ""
        opts.separator "Commands: run (default), subjects, init, cache clear, version, help"
        opts.separator "Line-range targeting: app/models/order.rb:15-30, app/models/order.rb:15"
        opts.separator ""
        opts.separator "Options:"

        register_execution_options(opts, opts_hash, requires)
        register_targeting_options(opts, opts_hash, spec_files, exclude_patterns, targets)
        register_mutation_options(opts, opts_hash, skip_sites, enable_ops, disable_ops)
        register_output_options(opts, opts_hash, flags)
      end
    end

    def register_execution_options(opts, opts_hash, requires)
      opts.on("-c", "--config FILE", "Path to YAML configuration file (default: .hurui.yml)") { |val| opts_hash[:config_file] = val }
      opts.on("-r", "--require PATH", "Require Ruby file or gem before loading config (for custom reporters/operators; repeatable)") { |val| requires << val }
      opts.on("-j", "--jobs N", Integer, "Parallel Zygote workers (default: auto P-cores)") { |val| opts_hash[:jobs] = val }
      opts.on("-t", "--timeout SEC", Float, "Per-mutation timeout in seconds") { |val| opts_hash[:timeout] = val }
      opts.on("--timeout-factor K", Float, "Adaptive timeout multiplier (default: 10)") { |val| opts_hash[:timeout_factor] = val }
      opts.on("--timeout-floor SEC", Float, "Adaptive timeout floor (default: 10)") { |val| opts_hash[:timeout_floor] = val }
      opts.on("--timeout-ceiling SEC", Float, "Adaptive timeout ceiling (default: 60)") { |val| opts_hash[:timeout_ceiling] = val }
      opts.on("--preload FILE", "Preload helper before forking (auto-detects rails_helper/spec_helper)") { |val| opts_hash[:preload] = val }
      opts.on("--no-preload", "Disable preload") { opts_hash[:preload] = false }
      opts.on("--[no-]copy-worker-databases", "Give each worker an isolated DB clone (SQLite/PostgreSQL/MySQL; default: on)") { |val| opts_hash[:copy_worker_databases] = val }
      opts.on("--pg-maintenance-db NAME", "PostgreSQL maintenance database for cloning/dropping (default: postgres)") { |val| opts_hash[:pg_maintenance_db] = val }
      opts.on("--sqlite-tmp-dir DIR", "Directory for cloned SQLite worker database files") { |val| opts_hash[:sqlite_tmp_dir] = val }
      opts.on("--[no-]baseline", "Run baseline check before mutating (default: on)") { |val| opts_hash[:baseline] = val }
      opts.on("--[no-]stop-on-kill", "Stop testing a mutation on first failing example (default: on)") { |val| opts_hash[:stop_on_kill] = val }
      opts.on("--[no-]incremental", "Cache per-method verdicts under cache_dir") { |val| opts_hash[:incremental] = val }
      opts.on("--cache-dir DIR", "Directory for incremental verdict cache (default: .hurui/cache)") { |val| opts_hash[:cache_dir] = val }
    end

    def register_targeting_options(opts, opts_hash, spec_files, exclude_patterns, targets)
      opts.on("--since REF", "Mutate only lines changed since Git REF (e.g. origin/main)") { |val| opts_hash[:since] = val }
      opts.on("--git-exclude PREFIXES", Array, "Path prefixes excluded during --since Git diff (comma-separated)") { |val| opts_hash[:git_exclude] = val }
      opts.on("--exclude PATTERNS", Array, "Exclude target file globs (comma-separated; repeatable)") { |val| exclude_patterns.concat(val) }
      opts.on("--target EXPR", "Filter subjects (Foo#bar, Foo., Foo*, source:glob; repeatable)") { |val| targets << val }
      opts.on("--spec FILES", Array, "Explicit RSpec files (comma-separated; repeatable)") { |val| spec_files.concat(val) }
      opts.on("--spec-dir DIR", "Include all *_spec.rb under DIR") { |val| spec_files << val }
      opts.on("--spec-pattern GLOB", "Filter resolved spec files by glob") { |val| opts_hash[:spec_pattern] = val }
      opts.on("--[no-]fallback-full-suite", "Fall back to all spec/**/*_spec.rb when unresolved") { |val| opts_hash[:fallback_to_full_suite] = val }
    end

    def register_mutation_options(opts, opts_hash, skip_sites, enable_ops, disable_ops)
      opts.on("--profile NAME", "Operator profile: default, light") { |val| opts_hash[:profile] = val.to_sym }
      opts.on("--light", "Shortcut for --profile light (smaller, low-noise operator set)") { opts_hash[:profile] = :light }
      opts.on("--enable-operators LIST", Array, "Run only specified mutation operators (comma-separated; repeatable)") { |val| enable_ops.concat(val) }
      opts.on("--disable-operators LIST", Array, "Disable specific mutation operators (comma-separated; repeatable)") { |val| disable_ops.concat(val) }
      opts.on("--skip-sites LIST", Array, "Skip noisy sites: logging,debug_output,error_messages,requires (repeatable)") { |val| skip_sites.concat(val) }
      opts.on("--[no-]skip-heredoc-literals", "Skip string mutations inside heredocs") { |val| opts_hash[:skip_heredoc_literals] = val }
      opts.on("--[no-]skip-uncovered", "Skip uncovered lines without executing specs (default: on)") { |val| opts_hash[:skip_uncovered] = val }
      opts.on("--[no-]probe-first", "Run method-body raise probe first to skip untested methods") { |val| opts_hash[:probe_first] = val }
    end

    def register_output_options(opts, opts_hash, flags)
      opts.on("-f", "--format FMT", "Output format: #{Reporter.formats.join(", ")}") { |val| opts_hash[:format] = val.to_sym }
      opts.on("--output FILE", "Write report to FILE instead of stdout") { |val| opts_hash[:output] = val }
      opts.on("--min-score FLOAT", Float, "Minimum mutation score (0.0..1.0) to pass") { |val| opts_hash[:min_score] = val }
      opts.on("--fail-fast [N]", Integer, "Stop and fail after N surviving mutants (default: 1)") { |val| opts_hash[:fail_fast] = val || 1 }
      opts.on("--[no-]suggest-tests", "Include RSpec test suggestions for surviving/uncovered mutations") { |val| opts_hash[:suggest_tests] = val }
      opts.on("--[no-]progress", "Show or disable progress indicator") { |val| opts_hash[:progress] = val }
      opts.on("--[no-]color", "Force ANSI colors on or off (default: auto; respects NO_COLOR)") { |val| opts_hash[:color] = val }
      opts.on("--stdin", "Read target file paths from stdin") { flags[:read_stdin] = true }
      opts.on("--[no-]include-killed", "Include killed mutations in JSON output") { |val| opts_hash[:include_killed] = val }
      opts.on("-v", "--[no-]verbose", "Include killed mutations in JSON output (alias for --include-killed)") { |val| opts_hash[:verbose] = val }
      opts.on("--[no-]debug", "Emit diagnostic warnings and worker stdout/stderr for troubleshooting") { |val| opts_hash[:debug] = val }
      opts.on("-q", "--[no-]quiet", "Suppress non-error text output") { |val| opts_hash[:quiet] = val }
      opts.on("-V", "--version", "Show version") { flags[:early_exit] = :version }
      opts.on("-h", "--help", "Show this help") { flags[:early_exit] = :help }
    end

    def starter_config_yaml
      <<~YAML
        # Hurui mutation testing configuration
        profile: default            # default | light
        format: text                # text | json | html | github
        min_score: 0.0              # 0.0..1.0; exit 1 if score is below threshold
        jobs: null                  # default: auto-detected CPU performance cores
        skip_uncovered: true        # mark uncovered lines without executing specs
        skip_heredoc_literals: false
        skip_sites: []              # logging, debug_output, error_messages, requires
        enable_operators: []        # optional allowlist of operator names
        disable_operators: []       # optional denylist of operator names
        exclude: []                 # globs or directory prefixes (e.g. app/models/legacy/**)
        probe_first: false          # run method-body raise probe to skip untested methods
        stop_on_kill: true          # stop on first failing example per mutation
        incremental: false          # cache per-method verdicts under cache_dir
        cache_dir: .hurui/cache
        fallback_to_full_suite: false
        copy_worker_databases: true # automatic SQLite/PostgreSQL/MySQL worker DB isolation
        suggest_tests: false
        spec_mappings: {}
        # Example:
        #   app/models/order.rb:
        #     - spec/models/order_spec.rb
        #     - spec/requests/checkout_spec.rb
        #   app/services/**/*.rb:
        #     - spec/services/
      YAML
    end
  end
end
