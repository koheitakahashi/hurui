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
        state = { config_file: nil, skip_config: false, requires: [], mutation: {}, reporting: {}, opts_hash: {} }
        show_help = false
        parser = build_parser(state) { show_help = true }
        parser.parse!(@argv)

        if show_help
          @stdout.puts parser
          return 0
        end

        unless @argv.empty?
          @stderr.puts "hurui: unexpected argument(s) for operators: #{@argv.join(" ")}"
          return 2
        end

        config = load_config(state)
        fmt = config.reporting.format
        raise ConfigurationError, "Unsupported format '#{fmt}' for `operators` command. Expected one of: text, json" unless %i[text json].include?(fmt)

        render_operators(config)
        0
      end

      private

      def load_config(state)
        opts = state[:opts_hash].dup
        opts[:require] = state[:requires] unless state[:requires].empty?
        opts[:mutation] = state[:mutation] unless state[:mutation].empty?
        reporting = state[:reporting].dup
        reporting[:format] = :text unless reporting.key?(:format)
        opts[:reporting] = reporting
        Config.load(state[:config_file], skip_config_file: state[:skip_config], **opts)
      end

      def build_parser(state, &on_help)
        OptionParser.new do |opts|
          opts.banner = "Usage: hurui operators [options]"
          opts.on("-c", "--config FILE", "Path to YAML configuration file") { |val| state[:config_file] = val }
          opts.on("--no-config", "Ignore .hurui.yml / config/hurui.yml") { state[:skip_config] = true }
          opts.on("-r", "--require PATH", "Require Ruby file or gem (repeatable)") { |val| state[:requires] << val }
          opts.on("--profile NAME", "Filter by profile: default, light") { |val| state[:mutation][:profile] = val.to_sym }
          opts.on("--light", "Shortcut for --profile light") { state[:mutation][:profile] = :light }
          opts.on("-f", "--format FMT", "Output format: text, json") { |val| state[:reporting][:format] = val.to_sym }
          opts.on("-q", "--[no-]quiet", "Suppress summary footer") { |val| state[:opts_hash][:quiet] = val }
          opts.on("-h", "--help", "Show this help", &on_help)
        end
      end

      def render_operators(config)
        entries = collect_entries(config)
        if config.reporting.json?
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
          spec = Mutator::Operators.spec_for(op_name)
          in_light = spec ? spec.light : !Mutator::Operators::LIGHT_EXCLUDED.include?(op_name)
          profiles = in_light ? %w[default light] : %w[default]
          { name: op_name.to_s, kind: is_custom ? "custom" : "builtin", profiles: profiles, description: spec ? spec.description : "" }
        end

        config.mutation.light? ? list.select { |entry| entry[:profiles].include?("light") } : list
      end
    end
  end
end
