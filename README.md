# hurui (ふるい)

[![CI](https://github.com/koheitakahashi/hurui/actions/workflows/ci.yml/badge.svg)](https://github.com/koheitakahashi/hurui/actions/workflows/ci.yml)

**Fast, Pure-Ruby mutation testing for Ruby & Rails (RSpec), powered by Prism and Mutant Schemata.**

`hurui` (ふるい = sieve) is a clean-slate, zero-native-extension mutation testing gem built specifically for speed, Rails compatibility, and long-term maintainability:

- **100% Pure Ruby (Zero Rust/C build needed)** — works in any Ruby `>= 3.3` CI container or teammate laptop with plain `bundle install`.
- **Statement-Level Mutant Schemata** — compiles mutations into compact `case $__hurui_m` switches so switching mutations takes nanoseconds (zero `eval`, zero method-cache churn), with last-statement deletion promotion and parse-time local-variable safety guards.
- **Official `Example#run` In-Memory RSpec Replay** — loads spec files once, captures per-example line coverage & durations in a single pass (cooperating cleanly with `SimpleCov`), and executes covering examples via RSpec's official `Example#run` API (full compatibility with `rspec-rails`, `let`, `before`/`after`/`around`, `rspec-mocks`, `VCR`, `DatabaseCleaner`).
- **Persistent Multi-Core Zygote Worker Pool** — forks persistent workers with Copy-on-Write memory sharing, adaptive micro-batch IPC, OS process-group timeouts (`SIGTERM -> SIGKILL`), `$__hurui_m = 0` self-healing state-contamination recovery, and fork-safe `ActiveRecord` worker DB isolation for **SQLite, PostgreSQL, and MySQL (`mysql2` / `trilogy`)** (plus `TEST_ENV_NUMBER` support).
- **Full Core Feature Set & Reports** — `default` / `--light` profiles, `--since <git-ref>`, `file:15-30` line targeting, `--exclude`, `--target`, `--spec` / `specs.mappings` / `--fallback-full-suite`, `--skip-sites`, `--incremental` cache, `--probe-first`, `--fail-fast`, `--suggest-tests`, and `text` / `json` / `html` / `github` reporters.
- **First-Class Sorbet (`sorbet-runtime`) Support** — automatically preserves runtime `sig` wrappers during Schemata and fallback redefinitions, safely mutates `final!` / `sig(:final)` / `override` / `private sig` / singleton `sig` methods, skips `sig { abstract... }` stubs, and mutates only the value expression inside `T.let` / `T.cast` / `T.must` / `T.unsafe` / `T.assert_type!` (skipping `T.absurd`).

## Benchmarks

Measured on **Apple M4 Pro** (14 cores, macOS 26.6.2) with **Ruby 3.4.13** (`+PRISM [arm64-darwin25]`), comparing **`hurui 0.1.0`** against **`evilution 1.6.1`** and **`mutant 0.17.1`** (`mutant-rspec 0.17.1`) across three identical synthetic RSpec (`3.13.2`) workloads.

All runs used matched parallelism (`-j 4`), 1 discarded warmup run, and report the **median end-to-end CLI wall time** across 3 measured runs (including Bundler, boot, parsing, baseline, execution, and reporting). Both `evilution` (`--preload spec/spec_helper.rb --example-targeting coverage -j 4`) and `mutant` (`--integration rspec --usage opensource -j 4`) were run with their fastest standard fork-isolated RSpec configurations.

> **Note on mutation counts vs. engine speed (`mut/s`)**: Like modern curated-operator tools (`PITest`, `cargo-mutants`, `Stryker`), `hurui` focuses on a high-signal operator set (plus `--light` for an even smaller low-noise subset), whereas `mutant` and `evilution` generate ~2.5–3.5× more exhaustive AST permutations (e.g., per-argument deletion/`nil`/`self` swaps) for the same code while achieving similar kill scores. **Because total mutation counts differ across tools, `Wall Throughput (mut/s)` and the `mut/s` speedup column below are the fair apples-to-apples measure of raw engine speed** — showing `hurui` executes **5.5×–19× more mutations per second** even after normalizing for mutation count.

### 1. Single Pure-Ruby Model (10 methods, 15 specs, `-j 4`)

| Tool | Mutations | Median Wall | Wall Throughput | Engine Speedup (`mut/s`) | Score |
| --- | ---: | ---: | ---: | --- | ---: |
| **`hurui` (default)** | 451 | **0.35s** | **1,302 mut/s** | **15.4× vs mutant / 19.2× vs evilution** | 88.25% |
| **`hurui --light`** | 312 | **0.31s** | **993 mut/s** | **11.7× vs mutant / 14.6× vs evilution** | 86.54% |
| `mutant` (`opensource`) | 1,210 | 14.31s | 85 mut/s | 1.0× (baseline) | 89.09% |
| `evilution` (`preload` + `coverage`) | 1,226 | 18.06s | 68 mut/s | 0.8× | 86.70% |

### 2. Multi-Class Pure-Ruby Suite (8 classes, 44 specs, `-j 4`)

| Tool | Mutations | Median Wall | Wall Throughput | Engine Speedup (`mut/s`) | Score |
| --- | ---: | ---: | ---: | --- | ---: |
| **`hurui` (default)** | 1,327 | **0.80s** | **1,669 mut/s** | **17.9× vs mutant / 16.2× vs evilution** | 80.71% |
| **`hurui --light`** | 1,012 | **0.84s** | **1,204 mut/s** | **12.9× vs mutant / 11.7× vs evilution** | 76.88% |
| `evilution` (`preload` + `coverage`) | 3,389 | 32.98s | 103 mut/s | 1.1× | 81.29% |
| `mutant` (`opensource`) | 3,508 | 37.63s | 93 mut/s | 1.0× (baseline) | 85.40% |

### 3. ActiveRecord + SQLite (`ActiveRecord 8.1.4.1`, `sqlite3 2.10.2` — 2 models, 17 transactional specs, `-j 4`)

| Tool | Mutations | Median Wall | Wall Throughput | Engine Speedup (`mut/s`) | Score |
| --- | ---: | ---: | ---: | --- | ---: |
| **`hurui` (default)** | 298 | **1.48s** | **201 mut/s** | **5.5× vs mutant / 6.3× vs evilution** | 88.93% |
| **`hurui --light`** | 251 | **1.44s** | **174 mut/s** | **4.8× vs mutant / 5.5× vs evilution** | 87.25% |
| `mutant` (`opensource`) | 832 | 22.88s | 36 mut/s | 1.0× (baseline) | 90.14% |
| `evilution` (`preload` + `coverage`) | 996 | 31.39s | 32 mut/s | 0.9× | 80.62% |

> **Why is `hurui` 5.5×–19× faster per mutation (`mut/s`)?**
> `evilution` and `mutant` fork a fresh process (and re-apply AST mutations) per mutation. `hurui` compiles mutations into a single Prism-generated Mutant Schemata switch and dispatches batches over persistent Copy-on-Write Zygote workers using RSpec's `Example#run` API (with isolated per-worker SQLite/PostgreSQL/MySQL databases on ActiveRecord workloads). On the small 2-model ActiveRecord benchmark, ~0.9s of `hurui`'s 1.48s wall time is one-time ActiveRecord boot and baseline coverage; on larger Rails test runs, per-mutation throughput scales further as startup amortizes.

## Installation

Add to your `Gemfile`:

```ruby
group :development, :test do
  gem "hurui"
end
```

Or install from GitHub before the first RubyGems release:

```ruby
group :development, :test do
  gem "hurui", github: "koheitakahashi/hurui"
end
```

## Requirements & Known Limitations

- **Ruby**: `>= 3.3.0` (uses the official `prism` parser).
- **OS**: Linux and macOS (requires POSIX `fork` and process groups; Windows is not supported).
- **Test Framework**: RSpec (`rspec-core` `>= 3.12, < 4.0` / `rspec-rails`). Minitest is not currently supported.
- **Sorbet**: Tested with `sorbet-runtime` `~> 0.5`.
- **Method Scope**: Targets statically defined `def` methods (instance, singleton, `module_function`, and `ActiveSupport::Concern` `class_methods`). Dynamically generated `define_method` bodies are skipped.
- **Incremental Cache Scope**: `--incremental` hashes each method body, its visibility and `# hurui:disable` operators, its resolved spec files, preload file, and active config/plugin file contents. Edits to collaborator classes, shared helpers (`spec/support/**`), or factories do not automatically invalidate cached verdicts — run `hurui cache clear` when changing shared test infrastructure.
- **Process Isolation for Programmatic Runs**: `Hurui::Integration::Rspec` loads specs into the current Ruby process's `RSpec.world` and uses `$__hurui_m` during execution; for repeated runs across different spec suites, invoke via CLI or `Hurui::RakeTask` (which spawns an isolated Ruby subprocess by default).

## Usage

```bash
# Generate a starter .hurui.yml (use --force to overwrite, --output to customize path)
bundle exec hurui init

# Run mutation testing on a file or directory
bundle exec hurui run app/models/order.rb

# PR diff mode with GitHub Actions inline annotations
bundle exec hurui run --since origin/main --format github

# Exclude legacy/generated files & use a CI-specific config
bundle exec hurui run app/models --exclude 'app/models/legacy/**' --config config/hurui.ci.yml

# Line-range & method targeting (repeatable --target)
bundle exec hurui run app/models/order.rb:15-40
bundle exec hurui run app/models/order.rb --target 'Order#total' --target 'Order.build'

# Explicit specs (e.g. non-matching spec names / request specs)
bundle exec hurui run app/models/order.rb --spec spec/models/order_spec.rb,spec/requests/checkout_spec.rb

# Operator filtering + multi-format reporting (text to stdout + HTML/JSON to files)
bundle exec hurui run app/services/billing.rb --disable-operators symbol_literal,call_to_nil --suggest-tests -f text -f html:tmp/hurui.html -f json:tmp/hurui.json

# Load custom reporters/operators via --require before config validation
bundle exec hurui run app/models/order.rb -r ./config/hurui_plugins.rb --format custom

# Incremental caching, cache cleanup/pruning & CI score gate
bundle exec hurui run app/services --incremental --min-score 0.85
bundle exec hurui cache clear
bundle exec hurui cache prune --max-entries 1000

# Inspect extracted subjects & available mutation operators
bundle exec hurui subjects app/models/order.rb
bundle exec hurui operators --light
```

### Exit Codes & Score Calculation

- **`0`**: Passed (`score >= min_score`, no baseline failure, no execution errors, no fail-fast stop, and at least one evaluated mutation if any were generated; `--since` or `--exclude` matching 0 files also exits `0`).
- **`1`**: Failed (score below `min_score`, baseline failed, `--fail-fast` triggered, execution error(s), or all mutations unresolved).
- **`2`**: CLI usage, invalid option, configuration, missing file, existing `init` file (without `--force`), or environment error.
- **`130`**: Interrupted (`SIGINT` / Ctrl-C).

Following the PITest / Stryker convention, mutation score is `(killed + timeouts) / (killed + timeouts + survived + uncovered)` — timed-out mutants indicate runaway loops or hangs caught by test execution and are surfaced as warnings in reports for visibility. If mutations exist but none could be evaluated (e.g. all `unresolved` or `error`), score is `0.00%` and the run exits `1`.

### Ruby API, Rake & Rails Integration

```ruby
# Pure programmatic execution (Config.new has zero filesystem/Git/require side effects)
report = Hurui.run(
  "app/models/order.rb",
  min_score: 0.85,
  mutation: { disable_operators: [:symbol_literal] },
  on_progress: ->(done:, total:, result:) { warn "#{done}/#{total} (#{result.status})" }
)
puts format("Score: %.2f%% (%s)", report.score * 100, report.passed? ? "PASS" : "FAIL")

# Load .hurui.yml (and configured require: plugins) explicitly, then derive immutable overrides
config = Hurui::Config.load(min_score: 0.85).with(mutation: { profile: :light })
report = Hurui.run(config, target_files: ["app/models/order.rb"])

# Custom reporter, operator (with metadata), and integration registration (loadable via `-r` or YAML `require:`)
class MyReporter < Hurui::Reporter::Base
  def structured? = true
  def render(report, color: false) = "score=#{report.score}\n"
end
Hurui.register_reporter(:custom, MyReporter)
Hurui.register_operator(
  :my_op,
  description: "Replace method body with nil",
  light: false,
  suggestion_hint: "Assert return value at %<location>s."
) do |def_node, ctx|
  ctx.emit_node(def_node.body, "nil", whole_body: true) if def_node.body
end

# Rakefile integration (spawns an isolated Ruby subprocess by default).
# In Rails apps, Hurui::Railtie registers `bundle exec rake hurui` automatically
# (unless a `:hurui` task is already defined; configure defaults via `.hurui.yml`,
# clear with `Rake::Task[:hurui].clear`, or register a custom task name).
# If `hurui` is required before `rails` or with `require: false`, add `require "hurui/railtie"`.
require "hurui/rake_task"
Hurui::RakeTask.new(:hurui) do |t|
  t.options = ["--since", "origin/main", "--min-score", "0.85"]
end
```

### Public API & SemVer Policy

Top-level `Hurui::*` entrypoints (`Hurui.run`, `Hurui.subjects`, `Hurui::Config`, `Hurui::ConfigLoader`, `Hurui::PluginLoader`, `Hurui::TargetResolver`, `Hurui::Subject`, `Hurui::Mutation`, `Hurui::MutationResult`, `Hurui::RunReport`, `Hurui::Runner`, `Hurui::CLI`, `Hurui::Cache`, `Hurui::RakeTask`, `Hurui::Railtie`), `Hurui::Reporter::*`, `Hurui::Integration::*`, and `Hurui::Mutator::{Context,Operators}` are marked `@api public` and typed in `sig/hurui.rbs`. Domain submodules under `Hurui::Source::*`, `Hurui::Worker::*`, `Hurui::Schemata::*`, `Hurui::Runner::Planner`, and `Hurui::Support::*` are `@api private`.

> **In-process execution note**: `Hurui.run` mutates process-global state (`RSpec.world`, `Coverage`, `$__hurui_m`, `$VERBOSE`, and `ENV["TEST_ENV_NUMBER"]`) and is not thread-safe. While added `$LOAD_PATH` entries, `Coverage` suspension, and context hooks are cleaned up on completion, prefer subprocess execution (CLI or `Hurui::RakeTask` with default `in_process = false`) when invoking Hurui repeatedly or from an existing application/test process.

### Sample Output

```text
Hurui v0.1.0 — PASS (score: 86.54%)
----------------------------------------------------------------
Total: 312 | Killed: 270 | Survived: 42 | Uncovered: 0 | Timeout: 0 | Error: 0
Duration: 0.188s (plan: 0.012s, base: 0.031s, exec: 0.145s) | 1660 mut/s

Findings (42):

  [SURVIVED] OrderPricing#discount (comparison_operator) at app/models/order_pricing.rb:42
    - if subtotal >= 10_000
    + if subtotal > 10_000
```

## Configuration (`.hurui.yml`)

Run `bundle exec hurui init` to create `.hurui.yml` (or place it at `config/hurui.yml`):

```yaml
# Top-level project settings
require: []                   # plugin Ruby files or gems loaded before validation
include: []                   # default target paths/directories (overridden by CLI args)
exclude: []                   # globs or directory prefixes (e.g. app/models/legacy/**)
min_score: 0.0                # 0.0..1.0; exit 1 if score is below threshold
jobs: null                    # default: auto-detected CPU cores (capped at 8)
fail_fast: null               # stop after N surviving mutants

mutation:
  profile: default            # default | light
  enable_operators: []        # optional allowlist of operator names (see `hurui operators`)
  disable_operators: []       # optional denylist of operator names (additive with CLI)
  skip_sites: []              # logging, debug_output, error_messages, requires, heredocs
  skip_uncovered: true        # mark uncovered lines without executing specs
  probe_first: false          # run method-body raise probe to skip untested methods

specs:
  preload: null               # null: auto-detect rails_helper/spec_helper, false: disable
  mappings:
    app/models/order.rb:
      - spec/models/order_spec.rb
      - spec/requests/checkout_spec.rb
    app/services/**/*.rb:     # globs and directories are also supported
      - spec/services/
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
  dir: .hurui/cache           # add `.hurui/` to your .gitignore
```

### Key CLI Options

| Flag | Description |
| --- | --- |
| `-c, --config FILE` / `--no-config` | Path to a custom YAML configuration file (default: `.hurui.yml` or `config/hurui.yml`), or ignore config files |
| `-r, --require PATH` | Require a Ruby file or gem before config validation (for custom reporters/operators/integrations; repeatable) |
| `--integration NAME` | Test-framework integration name (default: `rspec`) |
| `-j, --jobs N` | Number of persistent Zygote workers (default: auto-detected cores, capped at 8; pass `-j N` to override) |
| `--profile default\|light` / `--light` | Operator profile (`default` is thorough; `--light` skips operand promotion, symbol literal mutation, and call-to-nil for faster low-noise runs) |
| `--enable-operators LIST` / `--disable-operators LIST` | Fine-grained operator allowlist/denylist (comma-separated; repeatable) |
| `--since REF` | Mutate only lines changed since Git `REF` using merge-base + untracked files (e.g. `origin/main`) |
| `--stdin` | Read target file paths (or `file:line` specs) from standard input, one per line |
| `--exclude PATTERNS` | Exclude matching file globs or directory prefixes (comma-separated; repeatable; additive with YAML) |
| `--target EXPR` | Filter subjects (`Foo#bar`, `Foo.`, `Foo*`, `source:glob`; repeatable) |
| `--spec FILES` / `--spec-dir DIR` / `--spec-pattern GLOB` | Explicit or filtered RSpec files |
| `--[no-]fallback-full-suite` | Fall back to `spec/**/*_spec.rb` when spec auto-resolution finds no match |
| `--skip-sites LIST` | Skip noisy mutation sites (`logging,debug_output,error_messages,requires,heredocs`; repeatable) |
| `--[no-]skip-uncovered` | Mark uncovered lines as `uncovered` without running specs (default: on) |
| `-f, --format FMT[:FILE]` / `--output FILE` | Report format (`text`, `json`, `html`, `github`, or custom; repeatable with `FMT:FILE`) and output path |
| `--min-score FLOAT` / `--fail-fast [N]` | CI quality gate and early-stop controls (`--fail-fast` exits `1` when triggered) |
| `--[no-]incremental` / `--cache-dir DIR` / `--[no-]probe-first` | Digest caching (relative-offset safe) and untested-method short-circuiting |
| `--[no-]baseline` | Run baseline check, per-example coverage collection, and timing before mutating (default: on) |
| `-t, --timeout SEC` / `--timeout-factor K` / `--baseline-timeout SEC` | Fixed/adaptive per-mutation timeout and baseline suite timeout (default: 300s or 10x `--timeout`) |
| `--preload FILE` / `--no-preload` | Preload helper before forking (auto-detects `rails_helper` / `spec_helper`) |
| `--[no-]copy-worker-databases` / `--pg-maintenance-db` / `--sqlite-tmp-dir` | Automatic per-worker database cloning controls |
| `--[no-]suggest-tests` / `--[no-]color` / `--[no-]progress` | Targeted RSpec hints, ANSI coloring (respects `NO_COLOR`), and progress bar |
| `--[no-]include-killed` / `--[no-]debug` / `-q, --[no-]quiet` | Include killed mutations in text/JSON/HTML, emit debug logs & backtraces, or quiet output |

## Database Isolation Prerequisites (Rails / ActiveRecord)

When `-j > 1` and `database.copy_workers: true` (the default), `hurui` clones an isolated test database for **every** worker slot (`0..N-1`) so the primary test database is never mutated or altered during a run, and cleans up all clones on exit:

- **SQLite**: Checkpoints WAL (`PRAGMA wal_checkpoint(TRUNCATE)`) and copies the test DB file into an isolated temp directory per worker (works with Rails engines / dummy apps).
- **PostgreSQL**: Terminates active sessions on the template test DB (`pg_terminate_backend`), clones via `CREATE DATABASE ... TEMPLATE ...`, and drops clones via `DROP DATABASE ... WITH (FORCE)`. Requires the test DB user to have **`CREATEDB`** privilege.
- **MySQL (`mysql2` / `trilogy`)**: Clones table schemas, views, and existing rows per worker and drops clones on exit. Requires the test DB user to have **`CREATE`** and **`DROP`** database privileges. Note: MySQL triggers, stored routines, and events are not cloned; for large pre-seeded databases or multi-DB apps, prefer `TEST_ENV_NUMBER`.
- **Pre-provisioned / Multi-DB (`TEST_ENV_NUMBER`)**: If your app uses multiple ActiveRecord databases or your CI already provisions per-worker databases (e.g. `parallel_tests`), configure `database.yml` with `TEST_ENV_NUMBER` (or pass `--no-copy-worker-databases`); `hurui` sets `TEST_ENV_NUMBER` per worker slot automatically.

## Disabling Specific Methods or Operators

Add `# hurui:disable` on the `def` line, above the `def` (including above a Sorbet `sig { ... }` block), wrap a block with `# hurui:disable` / `# hurui:enable`, or disable specific operators (`# evilution:disable` is also recognized for zero-friction migration). Use `-- reason` to attach an explanation; mistyped operator names emit a warning rather than silently disabling the whole method:

```ruby
# hurui:disable -- diagnostic helper only
sig { void }
def debug_dump
  puts inspect
end

# hurui:disable string_literal, comparison_operator -- intentional boundary formatting
def formatted_threshold(n)
  n >= 10 ? "high" : "low"
end
```

## Development

```bash
bundle exec rake        # runs rspec, rubocop, rbs validate, and rbs:test runtime type verification
```

## License

MIT License.
