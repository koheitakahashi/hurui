# hurui (ふるい)

[![CI](https://github.com/koheitakahashi/hurui/actions/workflows/ci.yml/badge.svg)](https://github.com/koheitakahashi/hurui/actions/workflows/ci.yml)

**Fast, Pure-Ruby mutation testing for Ruby & Rails (RSpec), powered by Prism and Mutant Schemata.**

`hurui` (ふるい = sieve) is a clean-slate, zero-native-extension mutation testing gem built specifically for speed, Rails compatibility, and long-term maintainability:

- **100% Pure Ruby (Zero Rust/C build needed)** — works in any Ruby `>= 3.3` CI container or teammate laptop with plain `bundle install`.
- **Statement-Level Mutant Schemata** — compiles mutations into compact `case $__hurui_m` switches so switching mutations takes nanoseconds (zero `eval`, zero method-cache churn), with last-statement deletion promotion and parse-time local-variable safety guards.
- **Official `Example#run` In-Memory RSpec Replay** — loads spec files once, captures per-example line coverage & durations in a single pass (cooperating cleanly with `SimpleCov`), and executes covering examples via RSpec's official `Example#run` API (full compatibility with `rspec-rails`, `let`, `before`/`after`/`around`, `rspec-mocks`, `VCR`, `DatabaseCleaner`).
- **Persistent Multi-Core Zygote Worker Pool** — forks persistent workers with Copy-on-Write memory sharing, adaptive micro-batch IPC, OS process-group timeouts (`SIGTERM -> SIGKILL`), `$__hurui_m = 0` self-healing state-contamination recovery, and fork-safe `ActiveRecord` worker DB isolation for **SQLite, PostgreSQL, and MySQL (`mysql2` / `trilogy`)** (plus `TEST_ENV_NUMBER` support).
- **Full Core Feature Set & Reports** — `default` / `--light` profiles, `--since <git-ref>`, `file:15-30` line targeting, `--exclude`, `--target`, `--spec` / `spec_mappings` / `--fallback-full-suite`, `--skip-sites`, `--incremental` cache, `--probe-first`, `--fail-fast`, `--suggest-tests`, and `text` / `json` / `html` / `github` reporters.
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
- **Test Framework**: RSpec (`rspec-core` / `rspec-rails`). Minitest is not currently supported.
- **Method Scope**: Targets statically defined `def` methods (instance, singleton, `module_function`, and `ActiveSupport::Concern` `class_methods`). Dynamically generated `define_method` bodies are skipped.

## Usage

```bash
# Generate a starter .hurui.yml
bundle exec hurui init

# Run mutation testing on a file or directory
bundle exec hurui run app/models/order.rb

# PR diff mode with GitHub Actions inline annotations
bundle exec hurui run --since origin/main --format github

# Exclude legacy/generated files & use a CI-specific config
bundle exec hurui run app/models --exclude 'app/models/legacy/**' --config config/hurui.ci.yml

# Line-range & method targeting
bundle exec hurui run app/models/order.rb:15-40
bundle exec hurui run app/models/order.rb --target 'Order#total'

# Explicit specs (e.g. non-matching spec names / request specs)
bundle exec hurui run app/models/order.rb --spec spec/models/order_spec.rb,spec/requests/checkout_spec.rb

# Lightweight profile + test suggestions + self-contained HTML report
bundle exec hurui run app/services/billing.rb --light --suggest-tests --format html --output tmp/hurui.html

# Incremental caching & CI score gate
bundle exec hurui run app/services --incremental --min-score 0.85

# List extracted subjects
bundle exec hurui subjects app/models/order.rb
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

## Configuration (`.hurui.yml`)

Run `bundle exec hurui init` to create `.hurui.yml` (or place it at `config/hurui.yml`):

```yaml
profile: default            # default | light
format: text                # text | json | html | github
min_score: 0.0              # 0.0..1.0; exit 1 if score is below threshold
jobs: null                  # default: auto-detected CPU performance cores
skip_uncovered: true        # mark uncovered lines without executing specs
skip_heredoc_literals: false
skip_sites: []              # logging, debug_output, error_messages, requires
exclude: []                 # globs or directory prefixes to skip (e.g. app/models/legacy/**)
probe_first: false          # run method-body raise probe to skip untested methods
stop_on_kill: true          # stop on first failing example per mutation
incremental: false          # cache per-method verdicts in .hurui/cache
cache_dir: .hurui/cache
fallback_to_full_suite: false
copy_worker_databases: true # automatic SQLite/PostgreSQL/MySQL worker DB isolation
suggest_tests: false
spec_mappings:
  app/models/order.rb:
    - spec/models/order_spec.rb
    - spec/requests/checkout_spec.rb
```

### Key CLI Options

| Flag | Description |
| --- | --- |
| `-c, --config FILE` | Path to a custom YAML configuration file (default: `.hurui.yml` or `config/hurui.yml`) |
| `-j, --jobs N` | Number of persistent Zygote workers (default: auto P-cores) |
| `--profile default\|light` / `--light` | Operator profile (`default` is thorough; `--light` skips operand promotion, symbol-to-nil, and call-to-nil for faster low-noise runs) |
| `--since REF` | Mutate only lines changed since Git `REF` (e.g. `origin/main`) |
| `--exclude PATTERNS` | Exclude matching file globs or directory prefixes (comma-separated; repeatable) |
| `--target EXPR` | Filter subjects (`Foo#bar`, `Foo.`, `Foo*`, `source:app/services/**`) |
| `--spec FILES` / `--spec-dir DIR` / `--spec-pattern GLOB` | Explicit or filtered RSpec files |
| `--fallback-full-suite` | Fall back to `spec/**/*_spec.rb` when spec auto-resolution finds no match |
| `--skip-sites LIST` | Skip noisy mutation sites (`logging,debug_output,error_messages,requires`) |
| `-f, --format text\|json\|html\|github` / `--output FILE` | Report format (`github` emits inline GitHub Actions annotations) and output destination |
| `--min-score FLOAT` / `--fail-fast [N]` | CI quality gate and early-stop controls |
| `--incremental` / `--probe-first` | Digest caching and untested-method short-circuiting |
| `-t, --timeout SEC` / `--timeout-factor K` | Fixed or adaptive per-mutation process-group timeout |
| `--preload FILE` / `--no-preload` | Preload helper before forking (auto-detects `rails_helper` / `spec_helper`) |
| `--[no-]copy-worker-databases` | Enable or disable automatic per-worker database cloning |
| `--suggest-tests` | Print targeted RSpec hints for surviving/uncovered mutations |

## Database Isolation Prerequisites (Rails / ActiveRecord)

When `-j > 1` and `copy_worker_databases: true` (the default), `hurui` automatically provisions an isolated test database per worker and cleans it up on exit:

- **SQLite**: Checkpoints WAL (`PRAGMA wal_checkpoint(TRUNCATE)`) and copies the test DB file into an isolated temp directory per worker (works with Rails engines / dummy apps).
- **PostgreSQL**: Clones the test database via `CREATE DATABASE ... TEMPLATE ...` and drops clones via `DROP DATABASE ... WITH (FORCE)`. Requires the test DB user to have **`CREATEDB`** privilege.
- **MySQL (`mysql2` / `trilogy`)**: Clones table schemas and migration metadata per worker and drops clones on exit. Requires the test DB user to have **`CREATE`** and **`DROP`** database privileges.
- **Pre-provisioned DBs (`TEST_ENV_NUMBER`)**: If your CI already provisions per-worker databases (e.g. `parallel_tests`), pass `--no-copy-worker-databases` or configure `database.yml` with `TEST_ENV_NUMBER`; `hurui` sets `TEST_ENV_NUMBER` per worker slot automatically.

## Disabling Specific Methods

Add `# hurui:disable` on the `def` line or the line immediately above it (`# evilution:disable` is also recognized for zero-friction migration):

```ruby
# hurui:disable
def debug_dump
  puts inspect
end
```

## Development

```bash
bundle exec rspec
bundle exec rubocop
```

## License

MIT License.
