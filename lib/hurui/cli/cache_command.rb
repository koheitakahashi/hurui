# frozen_string_literal: true

require "optparse"

module Hurui
  class CLI
    # Implements `hurui cache clear` and `hurui cache prune` subcommands.
    #
    # @api private
    class CacheCommand
      VALUE_FLAGS = %w[-c --config --cache-dir --max-entries].freeze

      def initialize(argv, stdout:, stderr:)
        @argv = argv
        @stdout = stdout
        @stderr = stderr
      end

      def run
        sub = extract_subcommand!
        if sub.nil? || %w[-h --help].include?(sub)
          @stdout.puts "Usage: hurui cache <clear|prune> [--cache-dir DIR] [-c FILE]"
          return sub ? 0 : 2
        end

        case sub
        when "clear" then run_clear
        when "prune" then run_prune
        else
          @stderr.puts "hurui: unknown cache subcommand '#{sub}' (expected: clear, prune)"
          2
        end
      end

      private

      def extract_subcommand!
        idx = 0
        while idx < @argv.length
          arg = @argv[idx]
          break if arg == "--"

          if VALUE_FLAGS.include?(arg)
            idx += 2
          elsif arg.start_with?("-") && !%w[-h --help].include?(arg)
            idx += 1
          else
            return @argv.delete_at(idx)
          end
        end
        nil
      end

      def run_clear
        cache_opts = {}
        show_help = false
        parser = build_common_parser("Usage: hurui cache clear [options]", cache_opts) { show_help = true }
        parser.parse!(@argv)
        return print_help(parser) if show_help

        unless @argv.empty?
          @stderr.puts "hurui: unexpected argument(s) for cache clear: #{@argv.join(" ")}"
          return 2
        end

        cache_dir, config = resolve_cache_config(cache_opts)
        removed = Cache.new(dir: cache_dir, config: config).clear!
        @stdout.puts "Cleared #{removed} cached file(s) from #{cache_dir}"
        0
      end

      def run_prune
        cache_opts = {}
        max_entries = Cache::DEFAULT_MAX_ENTRIES
        show_help = false
        parser = build_common_parser("Usage: hurui cache prune [options]", cache_opts) { show_help = true }
        parser.on("--max-entries N", Integer, "Maximum cached verdict files to retain (default: #{Cache::DEFAULT_MAX_ENTRIES})") { |val| max_entries = val }
        parser.parse!(@argv)
        return print_help(parser) if show_help

        unless @argv.empty?
          @stderr.puts "hurui: unexpected argument(s) for cache prune: #{@argv.join(" ")}"
          return 2
        end

        raise ConfigurationError, "Invalid max_entries '#{max_entries}': must be >= 1" unless max_entries >= 1

        cache_dir, config = resolve_cache_config(cache_opts)
        removed = Cache.new(dir: cache_dir, config: config, max_entries: max_entries).prune!(max_entries: max_entries)
        @stdout.puts "Pruned #{removed} cached file(s) from #{cache_dir}"
        0
      end

      def resolve_cache_config(cache_opts)
        file_opts = cache_opts[:skip_config] ? {} : ConfigLoader.load(cache_opts[:config_file])
        root = file_opts[:root]
        raw_cache = file_opts[:cache]
        raise ConfigurationError, "Invalid cache section: expected a Hash, got #{raw_cache.class}" unless raw_cache.nil? || raw_cache.is_a?(Hash)

        cache_section = raw_cache || {}
        cache_dir = cache_opts[:cache_dir] || cache_section[:dir] || Config::SECTION_DEFAULTS[:cache][:dir]
        config = Config.new(root: root, cache: { dir: cache_dir })
        [config.cache.dir, config]
      end

      def build_common_parser(banner, cache_opts, &on_help)
        OptionParser.new do |opts|
          opts.banner = banner
          opts.on("-c", "--config FILE", "Path to YAML configuration file") { |val| cache_opts[:config_file] = val }
          opts.on("--no-config", "Ignore .hurui.yml / config/hurui.yml") { cache_opts[:skip_config] = true }
          opts.on("--cache-dir DIR", "Cache directory path") { |val| cache_opts[:cache_dir] = val }
          opts.on("-h", "--help", "Show this help", &on_help)
        end
      end

      def print_help(parser)
        @stdout.puts parser
        0
      end
    end
  end
end
