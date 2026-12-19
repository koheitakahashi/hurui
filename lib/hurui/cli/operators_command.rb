# frozen_string_literal: true

require "json"
require "optparse"

module Hurui
  class CLI
    # Implements `hurui operators` to inspect built-in and custom mutation operators.
    #
    # @api private
    class OperatorsCommand
      def initialize(argv, stdout:, stderr:)
        @argv = argv
        @stdout = stdout
        @stderr = stderr
      end

      def run
        opts_hash = {}
        requires = []
        show_help = false
        parser = build_parser(opts_hash, requires) { show_help = true }
        parser.parse!(@argv)

        if show_help
          @stdout.puts parser
          return 0
        end

        unless @argv.empty?
          @stderr.puts "hurui: unexpected argument(s) for operators: #{@argv.join(" ")}"
          return 2
        end

        opts_hash[:require] = requires unless requires.empty?
        opts_hash[:format] = :text unless opts_hash.key?(:format)
        config = Config.load(**opts_hash)
        raise ConfigurationError, "Unsupported format '#{config.format}' for `operators` command. Expected one of: text, json" unless %i[text json].include?(config.format)

        render_operators(config)
        0
      end

      private

      def build_parser(opts_hash, requires, &on_help)
        OptionParser.new do |opts|
          opts.banner = "Usage: hurui operators [options]"
          opts.on("-c", "--config FILE", "Path to YAML configuration file") { |val| opts_hash[:config_file] = val }
          opts.on("-r", "--require PATH", "Require Ruby file or gem (repeatable)") { |val| requires << val }
          opts.on("--profile NAME", "Filter by profile: default, light") { |val| opts_hash[:profile] = val.to_sym }
          opts.on("--light", "Shortcut for --profile light") { opts_hash[:profile] = :light }
          opts.on("-f", "--format FMT", "Output format: text, json") { |val| opts_hash[:format] = val.to_sym }
          opts.on("-q", "--[no-]quiet", "Suppress summary footer") { |val| opts_hash[:quiet] = val }
          opts.on("-h", "--help", "Show this help", &on_help)
        end
      end

      def render_operators(config)
        entries = collect_entries(config)
        if config.json?
          @stdout.puts JSON.pretty_generate(entries)
        else
          entries.each do |entry|
            desc = entry[:description].empty? ? "" : " — #{entry[:description]}"
            @stdout.puts format("%-28<name>s [%<kind>s] (%<profiles>s)%<desc>s", name: entry[:name], kind: entry[:kind], profiles: entry[:profiles].join(", "), desc: desc)
          end
          @stdout.puts "Total: #{entries.length} operators" unless config.quiet?
        end
      end

      def collect_entries(config)
        custom_keys = Mutator::Operators.custom_operator_entries.keys
        list = Mutator::Operators.names.map do |op_name|
          is_custom = custom_keys.include?(op_name)
          in_light = is_custom || !Mutator::Operators::LIGHT_EXCLUDED.include?(op_name)
          spec = Mutator::Operators.spec_for(op_name)
          profiles = in_light ? %w[default light] : %w[default]
          { name: op_name.to_s, kind: is_custom ? "custom" : "builtin", profiles: profiles, description: spec ? spec.description : "" }
        end

        config.light? ? list.select { |entry| entry[:profiles].include?("light") } : list
      end
    end
  end
end
