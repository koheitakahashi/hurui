# frozen_string_literal: true

require "fileutils"
require "optparse"

module Hurui
  class CLI
    # Implements `hurui init` to generate a starter `.hurui.yml` configuration file.
    #
    # @api private
    class InitCommand
      STARTER_YAML = <<~YAML
        # Hurui mutation testing configuration
        profile: default            # default | light
        format: text                # text | json | html | github
        min_score: 0.0              # 0.0..1.0; exit 1 if score is below threshold
        jobs: null                  # default: auto-detected CPU performance cores
        require: []                 # plugin Ruby files or gems loaded before validation
        skip_uncovered: true        # mark uncovered lines without executing specs
        skip_heredoc_literals: false
        skip_sites: []              # logging, debug_output, error_messages, requires
        enable_operators: []        # optional allowlist of operator names (see `hurui operators`)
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

      def initialize(argv, stdout:, stderr:)
        @argv = argv
        @stdout = stdout
        @stderr = stderr
      end

      def run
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
        File.write(path, STARTER_YAML)
        @stdout.puts "Created #{path}"
        0
      end
    end
  end
end
