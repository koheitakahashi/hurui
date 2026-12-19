# Configuration, CLI Reference & Database Isolation

## Configuration (`.hurui.yml`)

Run `bundle exec hurui init` to generate `.hurui.yml` (or place it at `config/hurui.yml`):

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

---

## CLI Subcommands & Options

### Subcommands

```bash
bundle exec hurui run [PATHS...] [OPTIONS]          # run mutation testing (default subcommand)
bundle exec hurui init [--force] [--output FILE]    # generate starter .hurui.yml
bundle exec hurui subjects [PATHS...] [-f json]     # inspect extracted subjects
bundle exec hurui operators [--light] [-f json]     # list built-in and custom operators
bundle exec hurui cache clear|prune [--max-entries] # manage incremental cache
bundle exec hurui version                           # print version
bundle exec hurui help [COMMAND]                    # show command help
```

Line targeting supports single-line (`file.rb:24`), closed range (`file.rb:15-40`), and open-ended (`file.rb:40-`) forms.

### Key CLI Options

| Flag | Description |
| --- | --- |
| `-c, --config FILE` / `--no-config` | Custom YAML configuration path (default: `.hurui.yml` or `config/hurui.yml`), or ignore config files |
| `-r, --require PATH` | Require a Ruby file or gem before config validation (repeatable; additive with YAML) |
| `--integration NAME` | Test-framework integration name (default: `rspec`) |
| `-j, --jobs N` | Number of persistent Zygote workers (default: auto-detected cores, capped at 8) |
| `--profile default\|light` / `--light` | Operator profile (`default` runs 36 operators; `--light` runs 31) |
| `--enable-operators LIST` / `--disable-operators LIST` | Operator allowlist/denylist (comma-separated; repeatable; `--disable-operators` is additive with YAML) |
| `--since REF` | Mutate only lines changed since Git `REF` via merge-base + untracked files |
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
| `--[no-]baseline` | Run baseline check, per-example coverage, and timing before mutating (default: on; `--no-baseline` skips coverage and adaptive timing) |
| `-t, --timeout SEC` / `--timeout-factor K` / `--baseline-timeout SEC` | Fixed/adaptive per-mutation timeout and baseline suite timeout (default: 300s or 10× `--timeout`) |
| `--preload FILE` / `--no-preload` | Preload helper before forking (auto-detects `rails_helper` / `spec_helper`) |
| `--[no-]copy-worker-databases` / `--pg-maintenance-db NAME` / `--sqlite-tmp-dir DIR` | Automatic per-worker database cloning controls |
| `--[no-]suggest-tests` / `--[no-]color` / `--[no-]progress` | Targeted RSpec hints, ANSI coloring (respects `NO_COLOR`), and progress bar |
| `--[no-]include-killed` / `--[no-]debug` / `-q, --[no-]quiet` | Include killed mutations in reports, emit debug logs & backtraces, or quiet output |
| `-V, --version` / `-h, --help` | Print version or command help |

---

## Built-In Operators & Spec Auto-Resolution

- **Operators**: Hurui ships with **36 built-in operators** (**31** active in `--light`, excluding `boolean_operand_promotion`, `binary_operand_promotion`, `symbol_literal`, `argument_removal`, and `call_to_nil`). Run `bundle exec hurui operators` to inspect the catalog.
- **Spec Resolution Precedence**:
  1. Explicit `--spec` / `--spec-dir` / `--spec-pattern`
  2. `specs.mappings` in `.hurui.yml` (exact paths, globs, or directories)
  3. Conventional path mirroring (including `app/controllers/*_controller.rb` → `spec/requests/*_spec.rb`, grouped subdirectories, and parent spec fallbacks)
  4. Full `spec/**/*_spec.rb` fallback when `--fallback-full-suite` is enabled

---

## Exit Codes & Score Calculation

- **`0`**: Passed (`score >= min_score`, no baseline failure, no execution errors, no fail-fast stop, and at least one evaluated mutation if any were generated; `--since` or `--exclude` matching 0 files also exits `0`).
- **`1`**: Failed (score below `min_score`, baseline failed, `--fail-fast` triggered, execution error(s), or all mutations unresolved).
- **`2`**: CLI usage, invalid option, configuration, missing file, existing `init` file (without `--force`), Git (`GitError`), unsupported platform, filesystem I/O, or environment error.
- **`130`**: Interrupted (`SIGINT` / Ctrl-C).

Following the PITest / Stryker convention, mutation score is `(killed + timeouts) / (killed + timeouts + survived + uncovered)` — timed-out mutants indicate runaway loops or hangs caught by test execution and are surfaced as warnings in reports for visibility. If mutations exist but none could be evaluated (e.g., all `unresolved` or `error`), score is `0.00%` and the run exits `1`.

---

## Database Isolation

Verified end-to-end across real-world Rails apps (`solidus`, `fat_free_crm`, `huginn`, `human-essentials`, `casa`) on **SQLite 3, PostgreSQL 17, and MySQL 8.4 (`trilogy` & `mysql2`)**.

When `-j > 1` and `database.copy_workers: true` (the default), `hurui` clones an isolated test database for every worker slot (`0..N-1`) so the primary test database is never altered, re-establishes secondary pools sharing the primary database (such as `connects_to` `:reading` roles), and cleans up all clones on exit (including `SIGINT`):

- **SQLite**: Checkpoints WAL (`PRAGMA wal_checkpoint(TRUNCATE)`) and copies the test DB file into an isolated temp directory per worker (uses APFS CoW on macOS, works with Rails engines / dummy apps; skips `:memory:` DBs).
- **PostgreSQL (`postgresql` / `postgis`)**: Overrides `statement_timeout = 0` / `lock_timeout = 0` on the maintenance connection (`pg_maintenance_db` with automatic `template1` fallback), terminates active sessions on the template test DB (`pg_terminate_backend`), clones via `CREATE DATABASE ... TEMPLATE ...`, and drops clones via `DROP DATABASE ... WITH (FORCE)` (with automatic fallback for PG < 13). Requires **`CREATEDB`** privilege.
- **MySQL (`mysql2` / `trilogy`)**: Clones table schemas, existing rows (preserving MySQL 8 `DEFAULT_GENERATED` columns while skipping `VIRTUAL`/`STORED` generated columns), views (including nested views in dependency order), and triggers per worker, and drops clones on exit. Requires **`CREATE`** and **`DROP`** privileges. Stored routines and events are not cloned; for large pre-seeded databases or multi-DB apps, prefer `TEST_ENV_NUMBER`.
- **Pre-provisioned / Multi-DB (`TEST_ENV_NUMBER`)**: If your `config/database.yml` actively interpolates `TEST_ENV_NUMBER` (supports `database:`, `url:`, and YAML symbols like `ssl_mode: :disabled`), `hurui` auto-detects it and sets `TEST_ENV_NUMBER` per worker slot. If those worker databases do not exist yet locally and `copy_workers: true`, `hurui` automatically falls back to cloning from the primary test database.

---

## Known Limitations

- **OS**: Linux and macOS (requires POSIX `fork` and process groups; Windows is not supported). On macOS, if your app loads Objective-C / Swift native extensions before forking and aborts with `SIGABRT`, run with `OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES`.
- **Test Framework**: RSpec (`rspec-core` `>= 3.12, < 4.0` / `rspec-rails`). Minitest is not currently supported.
- **Method Scope**: Targets statically defined `def` methods (instance, singleton, `module_function`, endless `def`, and `ActiveSupport::Concern` `class_methods`). Dynamically generated `define_method` bodies are skipped.
- **Incremental Cache Scope**: `--incremental` hashes each method body, its visibility and `# hurui:disable` operators, its resolved spec files, preload file, and active config/plugin file contents. Edits to collaborator classes, shared helpers (`spec/support/**`), or factories do not automatically invalidate cached verdicts — run `hurui cache clear` when changing shared test infrastructure.
