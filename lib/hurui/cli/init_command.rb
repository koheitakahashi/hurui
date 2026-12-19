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
        require: []                   # plugin Ruby files or gems loaded before validation
        include: []                   # default target paths/directories (overridden by CLI args)
        exclude: []                   # globs or directory prefixes (e.g. app/models/legacy/**)
        min_score: 0.0                # 0.0..1.0; exit 1 if score is below threshold
        jobs: null                    # default: auto-detected CPU cores (capped at 8)
        fail_fast: null               # stop after N surviving mutants

        mutation:
          profile: default            # default | light
          enable_operators: []        # optional allowlist of operator names (see `hurui operators`)
          disable_operators: []       # optional denylist of operator names
          skip_sites: []              # logging, debug_output, error_messages, requires, heredocs
          skip_uncovered: true        # mark uncovered lines without executing specs
          probe_first: false          # run method-body raise probe to skip untested methods

        specs:
          preload: null               # null: auto-detect rails_helper/spec_helper, false: disable
          mappings: {}
          # Example:
          #   app/models/order.rb:
          #     - spec/models/order_spec.rb
          #     - spec/requests/checkout_spec.rb
          #   app/services/**/*.rb:
          #     - spec/services/
          pattern: null
          fallback_full_suite: false

        reporting:
          format: text                # text | json | html | github (or list like [text, html:tmp/hurui.html])
          suggest_tests: false
          include_killed: false
          progress: true
          color: auto                 # auto | true | false

        timeout:
          seconds: null               # fixed timeout in seconds (null: adaptive)
          factor: 10.0                # adaptive timeout multiplier
          baseline_seconds: null      # baseline timeout in seconds (null: 300 or 10x timeout.seconds)

        database:
          copy_workers: true          # automatic SQLite/PostgreSQL/MySQL worker DB isolation
          pg_maintenance_db: postgres
          sqlite_tmp_dir: null

        cache:
          enabled: false              # cache per-method verdicts under cache.dir
          dir: .hurui/cache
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
