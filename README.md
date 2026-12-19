# hurui (ふるい)

[![CI](https://github.com/koheitakahashi/hurui/actions/workflows/ci.yml/badge.svg)](https://github.com/koheitakahashi/hurui/actions/workflows/ci.yml)
[![Gem Version](https://img.shields.io/gem/v/hurui)](https://rubygems.org/gems/hurui)
[![Ruby](https://img.shields.io/badge/ruby-%3E%3D%203.3-ruby.svg)](https://www.ruby-lang.org)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE.txt)

**Fast, Pure-Ruby mutation testing for Ruby & Rails (RSpec), powered by Prism and Mutant Schemata.**

`hurui` (ふるい = sieve) is a clean-slate, zero-native-extension mutation testing gem built specifically for speed, Rails compatibility, and high signal-to-noise fault detection:

- **100% Pure Ruby (Zero Rust/C build needed)** — works in any Ruby `>= 3.3` (tested on Ruby `3.3`, `3.4`, and `4.0`) CI container or teammate laptop with plain `bundle install`.
- **Statement-Level Mutant Schemata** — compiles mutations into compact `case $__hurui_m` switches so switching mutations takes nanoseconds (zero `eval`, zero method-cache churn), preserving lexical `Module.nesting`, `def self.*` constant lookup, visibility, last-statement deletion promotion, and parse-time local-variable safety guards.
- **Official `Example#run` In-Memory RSpec Replay** — loads spec files once, captures per-example line coverage & durations in a single pass (cooperating cleanly with `SimpleCov` and `rspec-retry`), prioritizes prior killer examples (`KillerHistory`), and executes covering examples via RSpec's official `Example#run` API (full compatibility with `rspec-rails`, `let`, `before`/`after`/`around`, `ActionView::TestCase` helper specs, `rspec-mocks`, `VCR`, `DatabaseCleaner`).
- **Persistent Multi-Core Zygote Worker Pool** — forks persistent workers with Copy-on-Write memory sharing, adaptive micro-batch IPC, OS process-group timeouts (`SIGTERM -> SIGKILL`), `$__hurui_m = 0` self-healing state-contamination recovery, and fork-safe `ActiveRecord` worker DB isolation for **SQLite, PostgreSQL, and MySQL (`mysql2` / `trilogy`)** (plus `TEST_ENV_NUMBER` and `connects_to` `:reading` pool support).
- **Curated High-Signal Operators (36 Built-In / 31 in `--light`)** — matches `mutant` and `evilution` on fault detection power while generating **~2.2–2.7× fewer mutations** and **~40% less survivor triage noise**.
- **Full Core Feature Set & Reports** — `default` / `--light` profiles, `--since <git-ref>`, `file:15` / `file:15-30` / `file:15-` line targeting, `--exclude`, `--target`, `--spec` / `specs.mappings` / `--fallback-full-suite`, `--skip-sites`, `--incremental` cache, `--probe-first`, `--fail-fast`, `--suggest-tests`, and `text` / `json` / `html` / `github` reporters.
- **First-Class Sorbet (`sorbet-runtime`) Support** — automatically preserves runtime `sig` wrappers during Schemata and fallback redefinitions, safely mutates `final!` / `sig(:final)` / `override` / `private sig` / singleton `sig` / endless `sig` methods, skips `sig { abstract... }` stubs, and mutates only the value expression inside `T.let` / `T.cast` / `T.assert_type!` / `T.bind` / `T.must` / `T.unsafe` (skipping `T.absurd` and `T.reveal_type`).

## Quick Start

Add `hurui` to your `Gemfile`:

```ruby
group :development, :test do
  gem "hurui", "~> 0.1"
end
```

Or install with Bundler:

```bash
bundle add hurui --group development,test
```

Run mutation testing on a file or your current PR diff:

```bash
bundle exec hurui init
bundle exec hurui run app/models/order.rb
bundle exec hurui run --since origin/main
```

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

## Comparison with Other Ruby Mutation Testing Gems

| Feature | **`hurui`** | **`mutant`** | **`mutineer`** | **`evilution`** |
| --- | --- | --- | --- | --- |
| **License** | **MIT** | Dual (OSS free / Commercial paid) | MIT | MIT |
| **Parser** | `prism` | `parser` / `unparser` | `prism` | `prism` |
| **Execution Engine** | **Mutant Schemata + Persistent Zygote Pool** | Fork per mutation | Surgical redefine / reload | Preload + Fork per mutation |
| **Test Frameworks** | RSpec / `rspec-rails` | RSpec, Minitest | RSpec, Minitest | RSpec, Minitest |
| **Built-In DB Isolation** | **SQLite, PostgreSQL, MySQL (`mysql2`/`trilogy`)** | External / `TEST_ENV_NUMBER` | External | External |
| **Sorbet (`sorbet-runtime`)** | **First-class (`sig`, `final!`, `T.*`)** | Limited | Limited | Partial |
| **Operator Philosophy** | **Curated high-signal (36 / 31 `--light`)** | Exhaustive AST | Minimal Tier 1 | Exhaustive AST |

## Benchmarks

Measured on **Apple M4 Pro** (14 cores, macOS 26.6.2) with **Ruby 3.4.13** (`+PRISM [arm64-darwin25]`), comparing **`hurui 0.1.0`** against the top 3 Ruby mutation testing gems by GitHub stars — **`mutant 0.17.1`** (`mutant-rspec 0.17.1`), **`mutineer 1.12.0`**, and **`evilution 1.6.1`** — across three identical RSpec (`3.13.2`) workloads.

Every tool (including `hurui`) was invoked via `bundle exec` inside its own isolated Gemfile and fresh temporary directory per iteration, with matched parallelism (`-j 4`), 1 discarded warmup run, and **median end-to-end CLI wall time** across 3 measured runs (including Bundler, boot, parsing, baseline, execution, and reporting; **0 errors** across all runs):

- `evilution`: `--preload spec/spec_helper.rb --example-targeting coverage --killer-first -j 4 --no-progress --format json`
- `mutant`: `--integration rspec --usage opensource -j 4`
- `mutineer`: `--framework rspec --boot spec/spec_helper.rb --strategy redefine --jobs 4 --format json`

> **Note on mutation counts vs. engine speed (`mut/s`)**: Like `PITest`, `cargo-mutants`, and `Stryker`, `hurui` uses a curated high-signal operator set (36 built-in; 31 in `--light`), whereas `mutant` and `evilution` generate ~2.4–2.7× more exhaustive AST permutations (including equivalent/low-signal swaps like `==` → `.equal?` or `[]` → `.fetch`) and `mutineer` uses a much smaller operator set (~5–6× fewer mutations). **Because total mutation counts differ across tools, `Wall Throughput (mut/s)` and `Engine Speedup (mut/s)` are the fair apples-to-apples measure of raw engine speed.**

### 1. Single Pure-Ruby Model (`OrderPricing`, 10 methods, `-j 4`)

| Tool | Mutations | Median Wall | Wall Throughput | Engine Speedup (`mut/s`) | Score |
| --- | ---: | ---: | ---: | --- | ---: |
| **`hurui` (default)** | 504 | **0.32s** | **1,562 mut/s** | **14.4× vs mutant / 14.9× vs evilution / 24.0× vs mutineer** | 78.57% |
| **`hurui --light`** | 343 | **0.35s** | **973 mut/s** | **9.0× vs mutant / 9.3× vs evilution / 14.9× vs mutineer** | 76.68% |
| `mutant` (`opensource`) | 1,226 | 11.35s | 108 mut/s | 1.0× (baseline) | 83.44% |
| `evilution` (`preload+cov+killer`) | 1,227 | 11.70s | 105 mut/s | 1.0× | 77.67% |
| `mutineer` (`redefine+boot`) | 94 | 1.44s | 65 mut/s | 0.6× | 88.30% |

### 2. Multi-Class Pure-Ruby Suite (`Billing::*`, 8 classes, `-j 4`)

| Tool | Mutations | Median Wall | Wall Throughput | Engine Speedup (`mut/s`) | Score |
| --- | ---: | ---: | ---: | --- | ---: |
| **`hurui` (default)** | 558 | **0.33s** | **1,670 mut/s** | **12.3× vs mutant / 10.7× vs evilution / 29.4× vs mutineer** | 74.19% |
| **`hurui --light`** | 364 | **0.33s** | **1,109 mut/s** | **8.2× vs mutant / 7.1× vs evilution / 19.6× vs mutineer** | 70.60% |
| `evilution` (`preload+cov+killer`) | 1,320 | 8.49s | 156 mut/s | 1.1× | 77.95% |
| `mutant` (`opensource`) | 1,354 | 9.97s | 136 mut/s | 1.0× (baseline) | 80.72% |
| `mutineer` (`redefine+boot`) | 90 | 1.59s | 57 mut/s | 0.4× | 78.90% |

### 3. ActiveRecord + SQLite (`ActiveRecord 8.1.4.1`, `sqlite3 2.10.2` — 2 models, transactional specs, `-j 4`)

| Tool | Mutations | Median Wall | Wall Throughput | Engine Speedup (`mut/s`) | Score |
| --- | ---: | ---: | ---: | --- | ---: |
| **`hurui` (default)** | 114 | **0.61s** | **188 mut/s** | **3.5× vs mutant / 3.4× vs evilution / 9.8× vs mutineer** | 78.07% |
| **`hurui --light`** | 82 | **0.57s** | **145 mut/s** | **2.7× vs mutant / 2.6× vs evilution / 7.5× vs mutineer** | 78.05% |
| `evilution` (`preload+cov+killer`) | 297 | 5.33s | 56 mut/s | 1.0× | 77.78% |
| `mutant` (`opensource`) | 270 | 5.01s | 54 mut/s | 1.0× (baseline) | 82.22% |
| `mutineer` (`redefine+boot`) | 25 | 1.29s | 19 mut/s | 0.4× | 96.00% |

> **Why is `hurui` 3.4×–29× faster per mutation (`mut/s`)?**
> `mutant` and `evilution` fork a fresh process (and re-apply AST mutations) per mutation. `hurui` compiles mutations into a single Prism-generated Mutant Schemata switch and dispatches batches over persistent Copy-on-Write Zygote workers using RSpec's `Example#run` API (with isolated per-worker SQLite/PostgreSQL/MySQL databases on ActiveRecord workloads). On the small 2-model ActiveRecord benchmark, ~0.4s of `hurui`'s 0.61s wall time is one-time ActiveRecord boot and baseline coverage; on larger Rails runs, per-mutation throughput scales further as startup amortizes.

### Fault Detection Power & Triage Signal

Does generating ~2.4× fewer mutations reduce real-world bug detection? We tested all four tools against:
1. **24 Seeded Weak-Test Gaps (100% line coverage, 0 baseline failures)** — realistic missing assertions covering boundary comparisons (`>=`/`>`), compound booleans, negated guards, arithmetic, literals, strings/symbols, safe navigation (`&.`), collection swaps, range inclusivity, collaborator side effects, early returns, `rescue`, regex anchors (`\A`/`\z`), hash contents, query `.order`, sorting, default kwargs, and rounding.
2. **Method-Level Survivor Recall** on the `single_model` and `multi_service` suites above (32 methods where `mutant` reports surviving mutants).

| Tool | 24 Seeded Gaps Detected | Seeded Mutations | Triage Noise (Survivors / Gap) | Method Recall vs `mutant` (`single_model` + `multi_service`) |
| --- | ---: | ---: | ---: | ---: |
| **`hurui` (default)** | **24 / 24 (100.0%)** | **187** | **3.08** | **32 / 32 (100.0%)** |
| **`hurui --light`** | **24 / 24 (100.0%)** | **139** | **2.50** | **31 / 32 (96.9%)** |
| `evilution` | 24 / 24 (100.0%) | 409 | 5.13 | 32 / 32 (100.0%) |
| `mutant` (`opensource`) | 23 / 24 (95.8%) | 499 | 5.26 | 32 / 32 (baseline) |
| `mutineer` | 9 / 24 (37.5%) | 23 | 1.11 | 14 / 32 (43.8%) |

`hurui` catches **100% of the seeded test gaps** and **100% of the methods flagged by `mutant`**, while cutting total mutations by **~2.4–2.7×** and reducing survivor triage overhead by **~40%**.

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

# Line-range & method targeting (single line, closed range, open-ended range; repeatable --target)
bundle exec hurui run app/models/order.rb:24
bundle exec hurui run app/models/order.rb:15-40
bundle exec hurui run app/models/order.rb:40-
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

# Inspect extracted subjects, built-in operators, version & help
bundle exec hurui subjects app/models/order.rb -f json
bundle exec hurui operators --light -f json
bundle exec hurui version
bundle exec hurui help run
```

### GitHub Actions PR Workflow

When using `--since origin/<base>` in GitHub Actions, set `fetch-depth: 0` so `git merge-base` can resolve the PR base commit:

```yaml
name: Mutation Testing
on:
  pull_request:

jobs:
  hurui:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - uses: ruby/setup-ruby@v1
        with:
          bundler-cache: true
      - name: Run hurui on PR diff
        run: bundle exec hurui run --since "origin/${{ github.base_ref }}" --format github --min-score 0.80
```

### Built-In Operators & Spec Auto-Resolution

- **Operators**: Hurui ships with **36 built-in operators** (**31** active in `--light`, which excludes `boolean_operand_promotion`, `binary_operand_promotion`, `symbol_literal`, `argument_removal`, and `call_to_nil`). Run `bundle exec hurui operators` (or `bundle exec hurui operators --light`) to inspect the full catalog.
- **Spec Resolution Precedence**:
  1. Explicit `--spec` / `--spec-dir` / `--spec-pattern`
  2. `specs.mappings` in `.hurui.yml` (exact paths, globs, or directories)
  3. Conventional path mirroring (including `app/controllers/*_controller.rb` → `spec/requests/*_spec.rb`, grouped subdirectories, and parent spec fallbacks)
  4. Full `spec/**/*_spec.rb` fallback when `--fallback-full-suite` is enabled

### Exit Codes & Score Calculation

- **`0`**: Passed (`score >= min_score`, no baseline failure, no execution errors, no fail-fast stop, and at least one evaluated mutation if any were generated; `--since` or `--exclude` matching 0 files also exits `0`).
- **`1`**: Failed (score below `min_score`, baseline failed, `--fail-fast` triggered, execution error(s), or all mutations unresolved).
- **`2`**: CLI usage, invalid option, configuration, missing file, existing `init` file (without `--force`), Git (`GitError`), unsupported platform, filesystem I/O, or environment error.
- **`130`**: Interrupted (`SIGINT` / Ctrl-C).

Following the PITest / Stryker convention, mutation score is `(killed + timeouts) / (killed + timeouts + survived + uncovered)` — timed-out mutants indicate runaway loops or hangs caught by test execution and are surfaced as warnings in reports for visibility. If mutations exist but none could be evaluated (e.g. all `unresolved` or `error`), score is `0.00%` and the run exits `1`.

## Configuration (`.hurui.yml`)

Run `bundle exec hurui init` to create `.hurui.yml` (or place it at `config/hurui.yml`):

```yaml
# Top-level project settings
require: []                   # plugin Ruby files or gems loaded before validation (additive with CLI)
include: []                   # default target paths/directories (overridden by CLI args)
exclude: []                   # globs or directory prefixes (e.g. app/models/legacy/**; additive with CLI)
min_score: 0.0                # 0.0..1.0; exit 1 if score is below threshold
jobs: null                    # default: auto-detected CPU cores (capped at 8)
fail_fast: null               # stop after N surviving mutants

mutation:
  profile: default            # default | light
  enable_operators: []        # optional allowlist of operator names (see `hurui operators`)
  disable_operators: []       # optional denylist of operator names (additive with CLI)
  skip_sites: []              # logging, debug_output, error_messages, requires, heredocs (additive with CLI)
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
  enabled: false              # cache per-method verdicts under cache.dir (auto-pruned at 2000 entries)
  dir: .hurui/cache           # add `.hurui/` to your .gitignore
```

### Key CLI Options

| Flag | Description |
| --- | --- |
| `-c, --config FILE` / `--no-config` | Path to a custom YAML configuration file (default: `.hurui.yml` or `config/hurui.yml`), or ignore config files |
| `-r, --require PATH` | Require a Ruby file or gem before config validation (for custom reporters/operators/integrations; repeatable; additive with YAML) |
| `--integration NAME` | Test-framework integration name (default: `rspec`) |
| `-j, --jobs N` | Number of persistent Zygote workers (default: auto-detected cores, capped at 8; pass `-j N` to override) |
| `--profile default\|light` / `--light` | Operator profile (`default` runs all 36 operators; `--light` runs 31, skipping operand promotion, symbol literals, argument removal, and call-to-nil) |
| `--enable-operators LIST` / `--disable-operators LIST` | Fine-grained operator allowlist/denylist (comma-separated; repeatable; `--disable-operators` is additive with YAML) |
| `--since REF` | Mutate only lines changed since Git `REF` using merge-base + untracked files (e.g. `origin/main`) |
| `--stdin` | Read target file paths (or `file:line` specs) from standard input, one per line |
| `--exclude PATTERNS` | Exclude matching file globs or directory prefixes (comma-separated; repeatable; additive with YAML) |
| `--target EXPR` | Filter subjects (`Foo`, `Foo#`, `Foo#bar`, `Foo.`, `Foo*`, `source:glob`; repeatable) |
| `--spec FILES` / `--spec-dir DIR` / `--spec-pattern GLOB` | Explicit or filtered RSpec files |
| `--[no-]fallback-full-suite` | Fall back to `spec/**/*_spec.rb` when spec auto-resolution finds no match |
| `--skip-sites LIST` | Skip noisy mutation sites (`logging,debug_output,error_messages,requires,heredocs`; repeatable; additive with YAML) |
| `--[no-]skip-uncovered` | Mark uncovered lines as `uncovered` without running specs (default: on) |
| `-f, --format FMT[:FILE]` / `--output FILE` | Report format (`text`, `json`, `html`, `github`, or custom; repeatable with `FMT:FILE`) and output path |
| `--min-score FLOAT` / `--fail-fast [N]` | CI quality gate and early-stop controls (`--fail-fast` defaults to `1` and exits `1` when triggered) |
| `--[no-]incremental` / `--cache-dir DIR` / `--[no-]probe-first` | Digest caching (relative-offset safe, auto-pruned at 2,000 entries) and untested-method short-circuiting |
| `--[no-]baseline` | Run baseline check, per-example coverage collection, and timing before mutating (default: on; `--no-baseline` also skips coverage collection and adaptive timing) |
| `-t, --timeout SEC` / `--timeout-factor K` / `--baseline-timeout SEC` | Fixed/adaptive per-mutation timeout and baseline suite timeout (default: 300s or 10x `--timeout`) |
| `--preload FILE` / `--no-preload` | Preload helper before forking (auto-detects `rails_helper` / `spec_helper`) |
| `--[no-]copy-worker-databases` / `--pg-maintenance-db NAME` / `--sqlite-tmp-dir DIR` | Automatic per-worker database cloning controls |
| `--[no-]suggest-tests` / `--[no-]color` / `--[no-]progress` | Targeted RSpec hints, ANSI coloring (respects `NO_COLOR`), and progress bar |
| `--[no-]include-killed` / `--[no-]debug` / `-q, --[no-]quiet` | Include killed mutations in text/JSON/HTML, emit debug logs & backtraces, or quiet output |
| `-V, --version` / `-h, --help` | Print version (`hurui version`) or command help (`hurui help [command]`) |

## Database Isolation Prerequisites (Rails / ActiveRecord)

Verified end-to-end across real-world Rails apps (`solidus`, `fat_free_crm`, `huginn`, `human-essentials`, `casa`) on **SQLite 3, PostgreSQL 17, and MySQL 8.4 (`trilogy` & `mysql2`)**.

When `-j > 1` and `database.copy_workers: true` (the default), `hurui` clones an isolated test database for **every** worker slot (`0..N-1`) so the primary test database is never mutated or altered during a run, re-establishes secondary pools sharing the primary database (such as `connects_to` `:reading` roles), and cleans up all clones on exit (including `SIGINT`):

- **SQLite**: Checkpoints WAL (`PRAGMA wal_checkpoint(TRUNCATE)`) and copies the test DB file into an isolated temp directory per worker (uses APFS CoW on macOS, works with Rails engines / dummy apps; skips `:memory:` DBs).
- **PostgreSQL (`postgresql` / `postgis`)**: Disables `statement_timeout` / `lock_timeout` on the maintenance connection (`pg_maintenance_db` with automatic `template1` fallback), terminates active sessions on the template test DB (`pg_terminate_backend`), clones via `CREATE DATABASE ... TEMPLATE ...`, and drops clones via `DROP DATABASE ... WITH (FORCE)` (with automatic fallback for PG < 13). Requires the test DB user to have **`CREATEDB`** privilege.
- **MySQL (`mysql2` / `trilogy`)**: Clones table schemas, existing rows (preserving MySQL 8 `DEFAULT_GENERATED` columns while skipping `VIRTUAL`/`STORED` generated columns), views (including nested views in dependency order), and triggers per worker, and drops clones on exit. Requires **`CREATE`** and **`DROP`** database privileges. Stored routines and events are not cloned; for large pre-seeded databases or multi-DB apps, prefer `TEST_ENV_NUMBER`.
- **Pre-provisioned / Multi-DB (`TEST_ENV_NUMBER`)**: If your `config/database.yml` actively interpolates `TEST_ENV_NUMBER` (supports both `database:` and `url:` entries as well as YAML symbols like `ssl_mode: :disabled`), `hurui` auto-detects it and sets `TEST_ENV_NUMBER` per worker slot. If the pre-provisioned worker databases do not exist yet locally and `copy_workers: true`, `hurui` automatically falls back to cloning from the primary test database.

## Ruby API, Rake & Rails Integration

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

Top-level `Hurui` entrypoints & registries (`Hurui.run`, `Hurui.subjects`, `Hurui.operators`, `Hurui.reporters`, `Hurui.integrations`, `Hurui.register_operator`, `Hurui.unregister_operator`, `Hurui.register_reporter`, `Hurui.unregister_reporter`, `Hurui.register_integration`, `Hurui.unregister_integration`), error classes (`Hurui::Error`, `Hurui::ConfigurationError`, `Hurui::EnvironmentError`, `Hurui::UnsupportedPlatformError`, `Hurui::TargetNotFoundError`, `Hurui::GitError`), core models & runners (`Hurui::Config`, `Hurui::Config::*`, `Hurui::ConfigLoader`, `Hurui::PluginLoader`, `Hurui::TargetResolver`, `Hurui::Subject`, `Hurui::Mutation`, `Hurui::MutationResult`, `Hurui::RunReport`, `Hurui::Runner`, `Hurui::CLI`, `Hurui::Cache`, `Hurui::RakeTask`, `Hurui::Railtie`), `Hurui::Reporter::*`, `Hurui::Integration::*`, and `Hurui::Mutator` (`Context`, `Operators`) are marked `@api public` and typed in `sig/hurui.rbs`. Domain submodules under `Hurui::Source::*`, `Hurui::Worker::*`, `Hurui::Schemata::*`, `Hurui::Runner::Planner`, and `Hurui::Support::*` are `@api private`.

> **In-process execution note**: `Hurui.run` mutates process-global state (`RSpec.world`, `Coverage`, `$__hurui_m`, `$VERBOSE`, and `ENV["TEST_ENV_NUMBER"]`) and is not thread-safe. While added `$LOAD_PATH` entries, `Coverage` suspension, and context hooks are cleaned up on completion, prefer subprocess execution (CLI or `Hurui::RakeTask` with default `in_process = false`) when invoking Hurui repeatedly or from an existing application/test process.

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

## Requirements & Known Limitations

- **Ruby**: `>= 3.3.0` (uses the official `prism` parser; tested on Ruby 3.3, 3.4, and 4.0).
- **OS**: Linux and macOS (requires POSIX `fork` and process groups; Windows is not supported). On macOS, if your app loads Objective-C / Swift native extensions before forking and aborts with `SIGABRT`, set `OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES`.
- **Test Framework**: RSpec (`rspec-core` `>= 3.12, < 4.0` / `rspec-rails`). Minitest is not currently supported.
- **Sorbet**: Tested with `sorbet-runtime` `~> 0.5` / `~> 0.6`.
- **Method Scope**: Targets statically defined `def` methods (instance, singleton, `module_function`, endless `def`, and `ActiveSupport::Concern` `class_methods`). Dynamically generated `define_method` bodies are skipped.
- **Incremental Cache Scope**: `--incremental` hashes each method body, its visibility and `# hurui:disable` operators, its resolved spec files, preload file, and active config/plugin file contents. Edits to collaborator classes, shared helpers (`spec/support/**`), or factories do not automatically invalidate cached verdicts — run `hurui cache clear` when changing shared test infrastructure.

## Development

```bash
bundle exec rake        # runs rspec, rubocop, rbs validate, and rbs:test runtime type verification
```

## License

MIT License.
