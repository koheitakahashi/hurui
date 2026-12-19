---
name: hurui
description: Run, configure, and triage mutation testing in Ruby & Rails (RSpec) projects with hurui (Pure-Ruby, Prism + Mutant Schemata + persistent Copy-on-Write Zygote workers). Covers PR diff runs (`--since origin/main --format github`), targeted spec routing (`--spec` / `spec_mappings`), `--light` / `--incremental` / `--suggest-tests`, systematically killing surviving mutations, diagnosing equivalent mutants (`# hurui:disable`), Rails DB isolation (SQLite / PostgreSQL / MySQL / `TEST_ENV_NUMBER`), and Sorbet (`sorbet-runtime` + `rbi/hurui.rbi`).
---

# hurui (ふるい)

Fast, 100% Pure-Ruby mutation testing for Ruby `>= 3.3` and Rails (`rspec-core` `~> 3.12+` / `rspec-rails`). Compiles Prism AST mutations into statement-level Mutant Schemata switches and replays covering RSpec examples in-memory via persistent Copy-on-Write Zygote workers.

## When to Use `hurui`

- **PR diff verification**: Run `--since origin/main` before opening or merging a PR to prove changed lines are behaviorally tested, not merely executed for line coverage.
- **Strengthening weak RSpec suites**: Expose missing boundary checks (`>=` vs `>`), untested branches, unasserted return values, and over-mocked specs.
- **Rails & ActiveRecord apps**: Fast multi-core mutation runs with automatic per-worker database cloning (SQLite, PostgreSQL, MySQL) and `rspec-rails` / transactional fixture compatibility.
- **Sorbet (`sorbet-runtime`) codebases**: Preserves runtime `sig` wrappers (`final!`, `sig(:final)`, `override`, `private sig`, singleton `sig`), skips `abstract` stubs, mutates only value expressions inside `T.let` / `T.cast` / `T.must` / `T.unsafe` / `T.assert_type!`, and skips `T.absurd` / `T.reveal_type`.

## Quick-Start Commands

```bash
# 1. Generate a starter .hurui.yml (use --force to overwrite)
bundle exec hurui init

# 2. PR diff mode with GitHub Actions inline annotations
bundle exec hurui run --since origin/main --format github

# 3. Run on a file, directory, line range, or specific method
bundle exec hurui run app/models/order.rb
bundle exec hurui run app/models/order.rb:15-40
bundle exec hurui run app/models/order.rb --target 'Order#total' --target 'Order.build'

# 4. Route to non-standard or integration/request specs
bundle exec hurui run app/models/order.rb \
  --spec spec/models/order_spec.rb,spec/requests/checkout_spec.rb

# 5. Fast low-noise feedback with actionable RSpec hints
bundle exec hurui run app/services/billing.rb --light --suggest-tests

# 6. Incremental caching + CI score gate + multi-format reports
bundle exec hurui run app/services --incremental --min-score 0.85 \
  -f text -f json:tmp/hurui.json -f html:tmp/hurui.html

# 7. Inspect subjects, operators, or manage the incremental cache
bundle exec hurui subjects app/models/order.rb
bundle exec hurui operators --light
bundle exec hurui cache clear
bundle exec hurui cache prune --max-entries 1000
```

### Key Flags & Profiles

| Need | Flag / Config | Notes |
|---|---|---|
| Fast low-noise profile | `--light` (`profile: light`) | Skips `boolean_operand_promotion`, `binary_operand_promotion`, `symbol_literal`, and `call_to_nil` |
| PR diff scope | `--since origin/main` | Mutates only lines changed since merge-base plus untracked files |
| Explicit spec routing | `--spec` / `spec_mappings` | Map source files/globs to one or more spec files or directories in `.hurui.yml` |
| Missing spec fallback | `--fallback-full-suite` | Falls back to `spec/**/*_spec.rb` when auto-resolution finds no matching spec |
| Incremental reruns | `--incremental` | Caches per-method verdicts under `.hurui/cache` (relative-offset safe) |
| Skip dead methods fast | `--probe-first` | Runs a `method_body_raise` probe first to short-circuit untested methods |
| Actionable hints | `--suggest-tests` | Emits targeted RSpec test suggestions per surviving/uncovered mutation |
| Suppress noisy sites | `--skip-sites logging,debug_output,error_messages,requires` | Also `--skip-heredoc-literals` and `--disable-operators LIST` |
| CI quality gate | `--min-score 0.85` / `--fail-fast [N]` | Score = `killed / (killed + survived + uncovered)` |

## Systematic Workflow: Killing Surviving Mutations

Follow this tight inner loop when strengthening tests:

1. **Run a scoped pass with hints**:
   ```bash
   bundle exec hurui run --since origin/main --suggest-tests --format text
   ```
   (Use `--format json` when parsing findings programmatically.)
2. **Triage findings by status**:
   - `uncovered`: No executed RSpec example hit the line — add a spec exercising that code path or map the right spec via `--spec` / `spec_mappings`.
   - `survived`: Specs executed the line, but none asserted the observable difference introduced by the mutant.
   - `unresolved`: No spec file matched the target file — configure `spec_mappings` or pass `--spec` / `--fallback-full-suite`.
3. **Map the surviving operator to a minimal, high-signal spec**:

| Surviving Operator | Typical Missing Assertion |
|---|---|
| `comparison_operator` (`>=` -> `>`, `==` -> `!=`) | Add a **boundary-value** test where left and right operands are equal. |
| `conditional_predicate` / `logical_operator` / `negation_removal` | Test **both** truthy and falsy outcomes, and each branch of `&&` / `\|\|` independently. |
| `safe_navigation` (`&.` -> `.`) | Pass `nil` as the receiver to prove `NoMethodError` is prevented. |
| `return_value_nil` / `method_body_nil` / `statement_deletion` | Assert the concrete return value or observable side effect (DB write, state change, raised error). |
| `method_swap` / `bang_method` / `chain_removal` | Use discriminating fixture data (e.g., mixed matching/non-matching items, duplicates, untrimmed strings, unsorted arrays). |
| `arithmetic_operator` / `compound_assignment` | Avoid inputs like `0`, `1`, or `2` where operators coincide (`2 + 2 == 2 * 2`); use non-trivial numbers. |
| `default_arg_nil` | Call the method omitting the optional parameter and assert default behavior. |
| `or_assign_to_assign` (`\|\|=` -> `=`) | Call when the variable/cache is already populated with a truthy value. |
| `rescue_body_raise` / `ensure_removal` | Trigger the rescued exception and assert recovery behavior or cleanup. |

4. **Re-verify in sub-second cycles** by targeting the exact line range or method:
   ```bash
   bundle exec hurui run app/models/order.rb:40-55
   bundle exec hurui run app/models/order.rb --target 'Order#discount'
   ```
5. **Diagnose genuine equivalent mutants** (only after confirming no observable behavioral difference exists):
   - First prefer project-wide noise filters in `.hurui.yml` (`skip_sites: [logging, debug_output, error_messages, requires]`, `skip_heredoc_literals: true`, or `disable_operators`).
   - For isolated equivalent mutants (e.g., an optimization fast-path whose result matches the slow-path, or a diagnostic helper), add a surgical `# hurui:disable` with an explicit reason (`-- reason`):

```ruby
# hurui:disable -- diagnostic logging helper only
sig { void }
def debug_dump
  Rails.logger.debug(inspect)
end

# hurui:disable comparison_operator -- equivalent fast-path for empty input
def normalized_total(amount)
  return 0 if amount <= 0

  amount.round
end
```

Supported scopes:
- Above `def` (including above a Sorbet `sig { ... }` block) or inline on the `def` line
- Operator-specific: `# hurui:disable string_literal, comparison_operator -- reason`
- Region-scoped: `# hurui:disable` ... `# hurui:enable`
- Note: `# evilution:disable` is also recognized for frictionless migration.

## Rails / ActiveRecord Database Isolation Prerequisites

When `-j > 1` and `copy_worker_databases: true` (the default), `hurui` provisions an isolated test database for **every** worker slot (`0..N-1`) and cleans up all clones on exit:

| Adapter | How `hurui` Isolates Workers | Required Prerequisites / Notes |
|---|---|---|
| **SQLite** | Checkpoints WAL (`PRAGMA wal_checkpoint(TRUNCATE)`) and copies the DB file into an isolated temp directory per worker | No extra privileges; optional `--sqlite-tmp-dir DIR` |
| **PostgreSQL** | Terminates sessions on template DB (`pg_terminate_backend`), clones via `CREATE DATABASE ... TEMPLATE ...`, drops via `DROP DATABASE ... WITH (FORCE)` | Test DB user must have **`CREATEDB`** privilege; optional `--pg-maintenance-db NAME` (default: `postgres`) |
| **MySQL (`mysql2` / `trilogy`)** | Clones table schemas, views, and existing rows per worker and drops clones on exit | Test DB user must have **`CREATE`** and **`DROP`** privileges. Triggers, stored routines, and events are not cloned; for large pre-seeded or multi-DB apps, prefer `TEST_ENV_NUMBER` |
| **Multi-DB / Pre-provisioned CI (`TEST_ENV_NUMBER`)** | `hurui` sets `TEST_ENV_NUMBER` per worker slot automatically | Append `<%= ENV["TEST_ENV_NUMBER"] %>` in `config/database.yml` and pass `--no-copy-worker-databases` if CI already provisions per-worker DBs |

## Programmatic API, Rake & Type Definitions

```ruby
# Programmatic execution (Config.new does not implicitly read .hurui.yml)
report = Hurui.run("app/models/order.rb", min_score: 0.85, profile: :light)
report.passed? # => true / false

# Load .hurui.yml and derive an immutable config with overrides
config = Hurui::Config.load(min_score: 0.85).with(suggest_tests: true)
report = Hurui.run(config, target_files: ["app/models/order.rb"])

# Rakefile integration (spawns an isolated Ruby subprocess by default)
require "hurui/rake_task"
Hurui::RakeTask.new(:hurui) do |task|
  task.options = ["--since", "origin/main", "--min-score", "0.85"]
end
```

- **Sorbet / Tapioca**: `hurui` ships `rbi/hurui.rbi` (`# typed: strong`) in the gem package. Run `bin/tapioca gem hurui` to import strict signatures automatically.
- **RBS / Steep**: `hurui` ships `sig/hurui.rbs` covering the public Ruby API.

## Exit Codes & Common Pitfalls

- **Exit codes**: `0` = passed (or 0 files matched `--since`/`--exclude`), `1` = failed (below `min_score`, baseline failed, `--fail-fast` triggered, execution error, or all mutations unresolved), `2` = CLI/config/missing-file/environment error, `130` = interrupted (`SIGINT`).
- **Requirements**: Ruby `>= 3.3`, Linux/macOS (requires POSIX `fork`), RSpec (`rspec-core` `>= 3.12, < 4.0`; Minitest is not supported).
- **Static `def` only**: Dynamically generated `define_method` bodies are skipped.
- **Incremental cache invalidation**: `--incremental` hashes each method body, its resolved specs, preload file, and active config/plugins. After editing shared test helpers (`spec/support/**`), factories, or collaborators, run `bundle exec hurui cache clear`.
- **Single-process programmatic runs**: `Hurui::RspecRunner` loads specs into `RSpec.world` and uses `$__hurui_m`; for repeated runs across different suites, prefer CLI or `Hurui::RakeTask` (subprocess-isolated by default).
