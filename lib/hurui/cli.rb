# frozen_string_literal: true

require "fileutils"
require "optparse"
require_relative "cli/init_command"
require_relative "cli/operators_command"

module Hurui
  # Command-line interface for `hurui`.
  #
  # Commands:
  #   hurui run [options] [files...]       (default)
  #   hurui subjects [options] [files...]
  #   hurui operators [options]
  #   hurui init [--force] [--output FILE]
  #   hurui cache clear [--cache-dir DIR]
  #   hurui version
  #   hurui help [command]
  #
  # Exit codes:
  #   0   - Passed (or command succeeded)
  #   1   - Failed (mutation score below min_score, baseline failed, fail-fast triggered, or execution errors)
  #   2   - Usage, CLI option, configuration, or environment error
  #   130 - Interrupted (SIGINT)
  #
  # @api public
  class CLI
    COMMANDS = %w[run subjects operators init cache version help].freeze
    LEADING_VALUE_FLAGS = %w[-c --config -r --require].freeze

    def initialize(argv, stdout: $stdout, stderr: $stderr, stdin: $stdin)
      @argv = argv.dup
      @stdout = stdout
      @stderr = stderr
      @stdin = stdin
      @debug_requested = @argv.include?("--debug")
      @implicit_run = false
    end

    def run
      command = extract_command!
      dispatch_command(command)
    rescue Interrupt
      @stderr.puts "\nhurui: interrupted."
      130
    rescue TargetNotFoundError => error
      @stderr.puts "hurui: #{format_target_not_found(error)}"
      @stderr.puts error.backtrace.join("\n") if @debug_requested && error.backtrace
      2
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
      when "version"   then run_version
      when "help"      then run_help
      when "init"      then InitCommand.new(@argv, stdout: @stdout, stderr: @stderr).run
      when "cache"     then run_cache
      when "subjects"  then run_subjects
      when "operators" then OperatorsCommand.new(@argv, stdout: @stdout, stderr: @stderr).run
      when "run"       then run_mutations
      else
        @stderr.puts "Unknown command: #{command}"
        2
      end
    end

    def extract_command!
      idx = scan_leading_global_flags
      token = @argv[idx]
      if token && COMMANDS.include?(token)
        @argv.delete_at(idx)
      elsif idx.zero? && %w[--version -V].include?(token)
        @argv.shift
        "version"
      elsif idx.zero? && %w[--help -h].include?(token)
        @argv.shift
        "help"
      else
        @implicit_run = true
        "run"
      end
    end

    def scan_leading_global_flags
      idx = 0
      while idx < @argv.length
        arg = @argv[idx]
        if LEADING_VALUE_FLAGS.include?(arg)
          idx += 2
        elsif arg.start_with?("--config=", "--require=")
          idx += 1
        else
          break
        end
      end
      idx
    end

    def format_target_not_found(error)
      return error.message unless @implicit_run

      missing = error.message.delete_prefix("Target file not found: ")
      return error.message if missing.include?("/") || missing.end_with?(".rb")

      suggestion = suggest_command(missing)
      suggestion ? "#{error.message} (did you mean command '#{suggestion}'?)" : error.message
    end

    def suggest_command(token)
      if defined?(DidYouMean::SpellChecker)
        match = DidYouMean::SpellChecker.new(dictionary: COMMANDS).correct(token).first
        return match if match
      end

      sorted = token.chars.sort
      COMMANDS.find { |cmd| cmd.length == token.length && cmd.chars.sort == sorted }
    end

    def run_version
      @stdout.puts "hurui #{Hurui::VERSION}"
      0
    end

    def run_help
      idx = scan_leading_global_flags
      subcmd = @argv[idx]
      if subcmd && COMMANDS.include?(subcmd) && !%w[help version].include?(subcmd)
        @argv = ["--help"]
        return dispatch_command(subcmd)
      end

      @stdout.puts build_run_parser({}, [], [], [], [], [], [])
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

      config.output_targets.each do |dest|
        raise ConfigurationError, "Unsupported format '#{dest.format}' for `subjects` command. Expected one of: text, json" unless %i[text json].include?(dest.format)
      end

      subjects = Runner.new(config: config, stderr: @stderr).extract_subjects
      needs_clean_stdout = config.output_targets.any? { |dest| dest.output.nil? && dest.format == :json }
      notice_io = needs_clean_stdout ? @stderr : @stdout
      config.output_targets.each do |dest|
        rendered = format_subjects_output(subjects, dest.format, quiet: config.quiet?)
        write_rendered_output(config, dest, rendered, notice_io: notice_io)
      end
      0
    end

    def format_subjects_output(subjects, format_sym, quiet:)
      if format_sym == :json
        require "json"
        payload = subjects.map do |subj|
          { name: subj.name, file: subj.file_path, start_line: subj.start_line, end_line: subj.end_line, visibility: subj.visibility }
        end
        "#{JSON.pretty_generate(payload)}\n"
      else
        lines = subjects.map { |subj| "#{subj.name} (#{subj.file_path}:#{subj.start_line}-#{subj.end_line})" }
        lines << "Total: #{subjects.length} subjects" unless quiet
        lines.empty? ? "" : "#{lines.join("\n")}\n"
      end
    end

    def write_rendered_output(config, dest, content, notice_io:)
      if dest.output
        output_path = config.resolve_in_root(dest.output)
        FileUtils.mkdir_p(File.dirname(output_path)) unless File.dirname(output_path) == "."
        File.write(output_path, content)
        notice_io.puts "Wrote #{dest.format} report to #{dest.output}" unless config.quiet?
      else
        @stdout.print(content)
      end
    end

    def run_mutations
      config, targets_specified = parse_run_config(banner: "Usage: hurui [run|subjects|operators|init|cache|version|help] [options] [files...]")
      return 0 if config == :early_exit

      if config.target_files.empty? && !targets_specified && config.since.nil?
        @stderr.puts "hurui: no target files specified (pass files, directories, or --since REF)."
        return 2
      end

      destinations = config.output_targets.map { |dest| [dest, Reporter.fetch(dest.format, config: config)] }
      needs_clean_stdout = destinations.any? { |dest, rep| dest.output.nil? && rep.structured? }

      report = with_clean_stdout_if_structured(needs_clean_stdout) do
        Runner.new(config: config, stderr: @stderr).call
      end

      notice_io = needs_clean_stdout ? @stderr : @stdout
      destinations.each { |dest, rep| write_report_destination(config, report, dest, rep, notice_io: notice_io) }
      report.passed? ? 0 : 1
    end

    def write_report_destination(config, report, dest, reporter, notice_io: @stdout)
      if dest.output
        output_path = config.resolve_in_root(dest.output)
        output_text = render_report(reporter, report, io: nil)
        FileUtils.mkdir_p(File.dirname(output_path)) unless File.dirname(output_path) == "."
        File.write(output_path, output_text)
        notice_io.puts "Wrote #{dest.format} report to #{dest.output}" unless config.quiet?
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

    def with_clean_stdout_if_structured(needs_clean_stdout)
      return yield unless needs_clean_stdout && @stdout == $stdout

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
      formats = []

      parser = build_run_parser(
        opts_hash, spec_files, exclude_patterns, skip_sites, targets, enable_ops, disable_ops, flags,
        requires: requires, formats: formats, banner: banner
      )
      files = parser.parse(@argv)

      return handle_early_exit(flags[:early_exit], parser) if flags[:early_exit]

      read_stdin_files(files) if flags[:read_stdin]
      apply_array_opts!(opts_hash, files, spec_files, exclude_patterns, skip_sites, targets, enable_ops, disable_ops, requires, formats)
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

    def apply_array_opts!(opts_hash, files, spec_files, exclude_patterns, skip_sites, targets, enable_ops, disable_ops, requires, formats)
      opts_hash[:target_files] = files unless files.empty?
      opts_hash[:spec_files] = spec_files unless spec_files.empty?
      opts_hash[:exclude] = exclude_patterns unless exclude_patterns.empty?
      opts_hash[:skip_sites] = skip_sites unless skip_sites.empty?
      opts_hash[:targets] = targets unless targets.empty?
      opts_hash[:enable_operators] = enable_ops unless enable_ops.empty?
      opts_hash[:disable_operators] = disable_ops unless disable_ops.empty?
      opts_hash[:require] = requires unless requires.empty?
      opts_hash[:formats] = formats unless formats.empty?
    end

    def build_run_parser(opts_hash, spec_files, exclude_patterns, skip_sites, targets, enable_ops, disable_ops = [], flags = {}, requires: [], formats: [], banner: nil)
      OptionParser.new do |opts|
        opts.banner = banner || "Usage: hurui [run|subjects|operators|init|cache|version|help] [options] [files...]"
        opts.separator ""
        opts.separator "Commands: run (default), subjects, operators, init, cache clear, version, help"
        opts.separator "Line-range targeting: app/models/order.rb:15-30, app/models/order.rb:15"
        opts.separator ""
        opts.separator "Options:"

        register_execution_options(opts, opts_hash, requires)
        register_targeting_options(opts, opts_hash, spec_files, exclude_patterns, targets)
        register_mutation_options(opts, opts_hash, skip_sites, enable_ops, disable_ops)
        register_output_options(opts, opts_hash, flags, formats)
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
      opts.on("--[no-]baseline", "Run baseline check, coverage collection, and timing before mutating (default: on)") { |val| opts_hash[:baseline] = val }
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

    def register_output_options(opts, opts_hash, flags, formats)
      opts.on("-f", "--format FMT", "Output format: #{Reporter.formats.join(", ")} (supports FMT:FILE; repeatable)") { |val| formats << val }
      opts.on("--output FILE", "Write report to FILE instead of stdout") { |val| opts_hash[:output] = val }
      opts.on("--min-score FLOAT", Float, "Minimum mutation score (0.0..1.0) to pass") { |val| opts_hash[:min_score] = val }
      opts.on("--fail-fast [N]", Integer, "Stop and fail after N surviving mutants (default: 1)") { |val| opts_hash[:fail_fast] = val || 1 }
      opts.on("--[no-]suggest-tests", "Include RSpec test suggestions for surviving/uncovered mutations") { |val| opts_hash[:suggest_tests] = val }
      opts.on("--[no-]progress", "Show or disable progress indicator") { |val| opts_hash[:progress] = val }
      opts.on("--[no-]color", "Force ANSI colors on or off (default: auto; respects NO_COLOR)") { |val| opts_hash[:color] = val }
      opts.on("--stdin", "Read target file paths from stdin") { flags[:read_stdin] = true }
      opts.on("--[no-]include-killed", "Include killed mutations in text, JSON, and HTML reports") { |val| opts_hash[:include_killed] = val }
      opts.on("-v", "--[no-]verbose", "Include killed mutations in text, JSON, and HTML reports (alias for --include-killed)") { |val| opts_hash[:verbose] = val }
      opts.on("--[no-]debug", "Emit diagnostic warnings and worker stdout/stderr for troubleshooting") { |val| opts_hash[:debug] = val }
      opts.on("-q", "--[no-]quiet", "Suppress non-error text output") { |val| opts_hash[:quiet] = val }
      opts.on("-V", "--version", "Show version") { flags[:early_exit] = :version }
      opts.on("-h", "--help", "Show this help") { flags[:early_exit] = :help }
    end
  end
end
