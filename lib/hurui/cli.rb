# frozen_string_literal: true

require "fileutils"
require "optparse"
require_relative "cli/cache_command"
require_relative "cli/init_command"
require_relative "cli/operators_command"
require_relative "cli/option_builder"
require_relative "cli/progress_bar"

module Hurui
  # Command-line interface for `hurui`.
  #
  # Commands:
  #   hurui run [options] [files...]       (default)
  #   hurui subjects [options] [files...]
  #   hurui operators [options]
  #   hurui init [--force] [--output FILE]
  #   hurui cache clear|prune [--cache-dir DIR]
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
    LEADING_BOOLEAN_FLAGS = %w[--no-config].freeze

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
      when "cache"     then CacheCommand.new(@argv, stdout: @stdout, stderr: @stderr).run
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
        elsif LEADING_BOOLEAN_FLAGS.include?(arg) || arg.start_with?("--config=", "--require=")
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
      if @argv.length == 1 && %w[-h --help].include?(@argv.first)
        @stdout.puts "Usage: hurui version"
        return 0
      end

      unless @argv.empty?
        @stderr.puts "hurui: unexpected argument(s) for version: #{@argv.join(" ")}"
        return 2
      end

      @stdout.puts "hurui #{Hurui::VERSION}"
      0
    end

    def run_help
      idx = scan_leading_global_flags
      rest = @argv[idx..] || []
      if rest.length > 1
        @stderr.puts "hurui: unexpected argument(s) for help: #{rest[1..].join(" ")}"
        return 2
      end

      subcmd = rest.first
      if subcmd && !%w[-h --help].include?(subcmd)
        unless COMMANDS.include?(subcmd)
          @stderr.puts "hurui: unknown command '#{subcmd}'"
          return 2
        end

        unless %w[help version].include?(subcmd)
          @argv = ["--help"]
          return dispatch_command(subcmd)
        end
      end

      @stdout.puts OptionBuilder.new(OptionBuilder.new_state).build
      0
    end

    def run_subjects
      config, _targets_specified = parse_run_config(banner: "Usage: hurui subjects [options] [files...]", command: :subjects)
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

      if config.target_files.empty? && config.include.empty? && !targets_specified && config.since.nil?
        @stderr.puts "hurui: no target files specified (pass files, directories, configure `include:` in .hurui.yml, or pass --since REF)."
        return 2
      end

      destinations = config.output_targets.map { |dest| [dest, Reporter.fetch(dest.format, config: config)] }
      needs_clean_stdout = destinations.any? { |dest, rep| dest.output.nil? && rep.structured? }

      progress_listener = config.progress? && @stderr.tty? ? ProgressBar.new(io: @stderr) : nil
      report = with_clean_stdout_if_structured(needs_clean_stdout) do
        Runner.new(config: config, stderr: @stderr, listener: progress_listener).call
      end

      notice_io = needs_clean_stdout ? @stderr : @stdout
      destinations.each { |dest, rep| write_report_destination(config, report, dest, rep, notice_io: notice_io) }
      report.passed? ? 0 : 1
    end

    def write_report_destination(config, report, dest, reporter, notice_io: @stdout)
      if dest.output
        output_path = config.resolve_in_root(dest.output)
        output_text = reporter.render(report, color: false)
        FileUtils.mkdir_p(File.dirname(output_path)) unless File.dirname(output_path) == "."
        File.write(output_path, output_text)
        notice_io.puts "Wrote #{dest.format} report to #{dest.output}" unless config.quiet?
      else
        return if config.quiet? && reporter.quiet_suppressible?

        output_text = reporter.render(report, color: config.reporting.color?(io: @stdout))
        @stdout.print(output_text)
      end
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

    def parse_run_config(banner:, command: :run)
      state = OptionBuilder.new_state
      builder = OptionBuilder.new(state, banner: banner)
      parser = command == :subjects ? builder.build_for_subjects : builder.build
      files = parser.parse(@argv)
      return handle_early_exit(state.flags[:early_exit], parser) if state.flags[:early_exit]

      read_stdin_files(files) if state.flags[:read_stdin]
      apply_state_arrays!(state, files)
      state.reporting[:format] = :text if command == :subjects && state.formats.empty?
      merge_section_states!(state)
      targets_specified = !files.empty? || !state.opts_hash[:since].nil?
      config = Config.load(
        state.flags[:config_file],
        skip_config_file: state.flags[:skip_config_file],
        **state.opts_hash
      )
      [config, targets_specified]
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

    def apply_state_arrays!(state, files)
      hash = state.opts_hash
      hash[:target_files] = files unless files.empty?
      hash[:spec_files] = state.spec_files unless state.spec_files.empty?
      hash[:exclude] = state.exclude_patterns unless state.exclude_patterns.empty?
      hash[:targets] = state.targets unless state.targets.empty?
      hash[:require] = state.requires unless state.requires.empty?
      state.mutation[:skip_sites] = state.skip_sites unless state.skip_sites.empty?
      state.mutation[:enable_operators] = state.enable_ops unless state.enable_ops.empty?
      state.mutation[:disable_operators] = state.disable_ops unless state.disable_ops.empty?
      state.reporting[:format] = state.formats unless state.formats.empty?
    end

    def merge_section_states!(state)
      hash = state.opts_hash
      %i[mutation specs reporting timeout database cache].each do |section|
        section_hash = state.public_send(section)
        hash[section] = section_hash unless section_hash.empty?
      end
    end
  end
end
