# hurui

[![CI](https://github.com/koheitakahashi/hurui/actions/workflows/ci.yml/badge.svg)](https://github.com/koheitakahashi/hurui/actions/workflows/ci.yml)
[![Gem Version](https://img.shields.io/gem/v/hurui)](https://rubygems.org/gems/hurui)
[![Ruby](https://img.shields.io/badge/ruby-%3E%3D%203.3-ruby.svg)](https://www.ruby-lang.org)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE.txt)

Fast mutation testing for Ruby & Rails (RSpec), powered by **Prism** and **Mutant Schemata**.

- **3.4×–29× faster** — Compiles mutations into Mutant Schemata and runs them in a persistent Copy-on-Write worker pool via RSpec's `Example#run`, instead of forking per mutation.
- **Same detection power, ~40% less noise** — 36 curated high-signal operators match `mutant` and `evilution` on fault detection while generating ~2.4× fewer mutations.
- **Built-in Rails parallel DB isolation** — Automatically clones per-worker test databases for SQLite, PostgreSQL, and MySQL (`mysql2` / `trilogy`) with automatic cleanup.

## Quick Start

```bash
bundle add hurui --group development,test
```

Run mutation testing on a file or your current PR diff:

```bash
bundle exec hurui run app/models/order.rb
bundle exec hurui run --since origin/main
```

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

## Benchmarks & Detection Power

Measured on **Apple M4 Pro** (Ruby 3.4.13, `-j 4`, median of 3 runs via `bundle exec`) against the top 3 Ruby mutation testing gems by GitHub stars:

| Tool | Pure-Ruby Model<br>(`mut/s` / Wall) | Multi-Class Suite<br>(`mut/s` / Wall) | ActiveRecord + SQLite<br>(`mut/s` / Wall) | 24 Seeded Gaps<br>Detected | Triage Noise<br>(Surv / Gap) |
| --- | ---: | ---: | ---: | ---: | ---: |
| **`hurui`** | **1,562** / **0.32s** | **1,670** / **0.33s** | **188** / **0.61s** | **24 / 24 (100%)** | **3.08** |
| `mutant` (`0.17.1`) | 108 / 11.35s | 136 / 9.97s | 54 / 5.01s | 23 / 24 (96%) | 5.26 |
| `evilution` (`1.6.1`) | 105 / 11.70s | 156 / 8.49s | 56 / 5.33s | 24 / 24 (100%) | 5.13 |
| `mutineer` (`1.12.0`) | 65 / 1.44s | 57 / 1.59s | 19 / 1.29s | 9 / 24 (38%) | 1.11 |

`hurui` also achieves **32 / 32 (100%)** method-level recall against `mutant` across the pure-Ruby suites while generating ~2.4× fewer mutations. See [docs/benchmarks.md](docs/benchmarks.md) for full tables, commands, and methodology.

### How Hurui Compares

| | `hurui` | `mutant` | `mutineer` | `evilution` |
| --- | --- | --- | --- | --- |
| **License** | **MIT** | OSS / Paid commercial | MIT | MIT |
| **Engine** | **Mutant Schemata + Zygote Pool** | Fork per mutation | Redefine / reload | Preload + Fork per mutation |
| **DB Isolation** | **SQLite, PostgreSQL, MySQL** | External | External | External |
| **Sorbet (`sig`, `T.*`)** | **First-class** | Limited | Limited | Partial |
| **Frameworks** | RSpec | RSpec, Minitest | RSpec, Minitest | RSpec, Minitest |

## Usage

```bash
# Generate a starter .hurui.yml
bundle exec hurui init

# Run on files, directories, line ranges, or specific methods
bundle exec hurui run app/models/order.rb:15-40
bundle exec hurui run app/models/order.rb --target 'Order#total'

# Fast low-noise profile, incremental cache, and CI score gate
bundle exec hurui run app/services --light --incremental --min-score 0.85

# Output multiple report formats (text, json, html, github)
bundle exec hurui run app/models/order.rb -f text -f html:tmp/hurui.html -f json:tmp/hurui.json

# Inspect subjects or built-in operators (36 default / 31 --light)
bundle exec hurui subjects app/models/order.rb
bundle exec hurui operators --light
```

### Key Options

| Flag | Description |
| --- | --- |
| `-j, --jobs N` | Parallel Zygote workers (default: auto-detected cores, capped at 8) |
| `--since REF` | Mutate only lines changed since Git `REF` (e.g. `origin/main`) |
| `--light` | Faster low-noise profile (31 of 36 built-in operators) |
| `--target EXPR` | Filter subjects (`Foo`, `Foo#bar`, `Foo.`, `Foo*`, `source:glob`) |
| `--exclude PATTERNS` | Exclude matching file globs or directory prefixes |
| `--spec FILES` | Explicit RSpec files (overrides spec auto-resolution) |
| `-f, --format FMT[:FILE]` | Report format (`text`, `json`, `html`, `github`; repeatable) |
| `--min-score FLOAT` | CI quality gate (`0.0..1.0`; exit `1` if below threshold) |
| `--fail-fast [N]` | Stop after `N` surviving mutants (default: `1`) |
| `--incremental` | Cache per-method verdicts under `.hurui/cache` |
| `--suggest-tests` | Show targeted RSpec hints for surviving mutants |
| `-c, --config FILE` | Custom `.hurui.yml` path (`--no-config` to ignore) |

See [docs/configuration.md](docs/configuration.md) for all CLI flags, `.hurui.yml` settings, and exit codes.

## Rails & Databases

`hurui` works out of the box with `rspec-rails`, `SimpleCov`, `rspec-retry`, `VCR`, and `DatabaseCleaner`, and auto-registers `bundle exec rake hurui` via `Hurui::Railtie`.

When running in parallel (`-j > 1`), `hurui` automatically clones an isolated test database per worker and cleans up all clones on exit (including `SIGINT`):

- **SQLite** — WAL checkpoint + per-worker file copy (APFS CoW on macOS, works with engines/dummy apps).
- **PostgreSQL / PostGIS** — `CREATE DATABASE ... WITH TEMPLATE` (requires `CREATEDB`).
- **MySQL (`mysql2` / `trilogy`)** — Clones tables, rows (`DEFAULT_GENERATED`-safe), nested views, and triggers (requires `CREATE` / `DROP`).
- **`TEST_ENV_NUMBER` & `connects_to`** — Auto-detects active `TEST_ENV_NUMBER` configs (falling back to cloning if worker DBs aren't provisioned yet) and re-establishes `:reading` pools sharing the primary DB.

## GitHub Actions

Use `fetch-depth: 0` with `--since` so `git merge-base` can resolve the PR base commit:

```yaml
name: Mutation Testing
on: [pull_request]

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
      - run: bundle exec hurui run --since "origin/${{ github.base_ref }}" --format github --min-score 0.80
```

## Disabling Mutations

Use `# hurui:disable` (or `# evilution:disable`) on a `def`, above a `def` / Sorbet `sig`, or around a block:

```ruby
# hurui:disable -- diagnostic helper only
def debug_dump
  puts inspect
end

# hurui:disable string_literal, comparison_operator -- boundary formatting
def formatted_threshold(n)
  n >= 10 ? "high" : "low"
end
```

## Documentation

- [Configuration, CLI Options, Exit Codes & DB Prerequisites](docs/configuration.md)
- [Benchmarks & Fault Detection Study](docs/benchmarks.md)
- [Ruby API, Custom Operators/Reporters, Rake & Sorbet](docs/ruby-api.md)
- [Changelog](CHANGELOG.md)

## Requirements

- **Ruby** `>= 3.3.0` (Linux and macOS; Windows is not supported)
- **RSpec** (`rspec-core` `>= 3.12, < 4.0` / `rspec-rails`; Minitest is not currently supported)

## Development

```bash
bundle exec rake # runs rspec, rubocop, rbs validate, and rbs:test
```

## License

MIT License. See [LICENSE.txt](LICENSE.txt).
