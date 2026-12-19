---
name: hurui
description: Run, configure, and triage mutation testing in Ruby and Rails (RSpec) projects with hurui (Pure-Ruby, Prism, Mutant Schemata, and persistent Copy-on-Write Zygote workers). Covers PR diff runs (`--since origin/main --format github`), targeted spec routing (`--spec` and `specs.mappings`), `--light`, `--incremental`, `--suggest-tests`, killing surviving mutations, diagnosing equivalent mutants (`# hurui:disable`), Rails DB isolation (SQLite, PostgreSQL, MySQL, `TEST_ENV_NUMBER`), and Sorbet (`sorbet-runtime` and `rbi/hurui.rbi`).
---

# hurui

Fast, Pure-Ruby mutation testing for Ruby `>= 3.3` and Rails (`rspec-core` `>= 3.12, < 4.0` and `rspec-rails`). Compiles Prism AST mutations into statement-level Mutant Schemata switches and replays covering RSpec examples in-memory via persistent Copy-on-Write Zygote workers.

## When to use `hurui`

- **PR diff verification.** Run `--since origin/main` before opening or merging a PR to prove changed lines are behaviorally tested, not merely executed for line coverage.
- **Strengthening weak RSpec suites.** Expose missing boundary checks (`>=` vs `>`), untested branches, unasserted return values, and over-mocked specs.
- **Rails and ActiveRecord apps.** Fast multi-core mutation runs with automatic per-worker database cloning (SQLite, PostgreSQL, MySQL) and `rspec-rails` transactional fixture compatibility.
- **Sorbet (`sorbet-runtime`) codebases.** Preserves runtime `sig` wrappers (`final!`, `sig(:final)`, `override`, `private sig`, singleton `sig`, endless `sig`), skips `abstract` stubs, mutates only value expressions inside `T.let`, `T.cast`, `T.assert_type!`, `T.bind`, `T.must`, and `T.unsafe`, and skips `T.absurd` and `T.reveal_type`.

## Quick-start commands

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

# 6. Incremental caching, CI score gate, and multi-format reports
bundle exec hurui run app/services --incremental --min-score 0.85 \
  -f text -f json:tmp/hurui.json -f html:tmp/hurui.html

# 7. Inspect subjects, operators, or manage the incremental cache
bundle exec hurui subjects app/models/order.rb
bundle exec hurui operators --light
bundle exec hurui cache clear
bundle exec hurui cache prune --max-entries 1000
```

### Key flags and configuration

| Need | Flag or `.hurui.yml` key | Notes |
| --- | --- | --- |
| Fast low-noise profile | `--light` (`mutation.profile: light`) | Runs 31 of 36 built-in operators, skipping `boolean_operand_promotion`, `binary_operand_promotion`, `symbol_literal`, `argument_removal`, and `call_to_nil` |
| PR diff scope | `--since origin/main` | Mutates only lines changed since merge-base plus untracked files |
| Explicit spec routing | `--spec` / `specs.mappings` | Map source files, globs, or directories to spec files or directories in `.hurui.yml` |
| Missing spec fallback | `--fallback-full-suite` (`specs.fallback_full_suite`) | Falls back to `spec/**/*_spec.rb` when auto-resolution finds no matching spec |
| Incremental reruns | `--incremental` (`cache.enabled`) | Caches per-method verdicts under `.hurui/cache` (relative-offset safe, auto-pruned at 2,000 entries) |
| Skip dead methods fast | `--probe-first` (`mutation.probe_first`) | Runs a `method_body_raise` probe first to short-circuit untested methods |
| Actionable hints | `--suggest-tests` (`reporting.suggest_tests`) | Emits targeted RSpec test suggestions per surviving or uncovered mutation |
| Suppress noisy sites | `--skip-sites logging,debug_output,error_messages,requires,heredocs` | Also `mutation.skip_sites` and `--disable-operators LIST` (`mutation.disable_operators`) |
| CI quality gate | `--min-score 0.85` / `--fail-fast [N]` | Score is `(killed + timeouts) / (killed + timeouts + survived + uncovered)` |

## Systematic workflow for killing surviving mutations

Follow this loop when strengthening tests:

1. **Run a scoped pass with hints.**
   ```bash
   bundle exec hurui run --since origin/main --suggest-tests --format text
   ```
   Use `--format json` when parsing findings programmatically.
2. **Triage findings by status.**
   - `uncovered`: No executed RSpec example hit the line. Add a spec exercising that code path or map the right spec via `--spec` or `specs.mappings`.
   - `survived`: Specs executed the line, but none asserted the observable difference introduced by the mutant.
   - `unresolved`: No spec file matched the target file. Configure `specs.mappings` or pass `--spec` or `--fallback-full-suite`.
3. **Map the surviving operator to a minimal spec.**

| Surviving operator | Typical missing assertion |
| --- | --- |
| `comparison_operator` (`>=` -> `>`, `==` -> `!=`) | Add a boundary-value test where left and right operands are equal. |
| `conditional_predicate`, `logical_operator`, `negation_removal` | Test both truthy and falsy outcomes, and each branch of `&&` and `\|\|` independently. |
| `safe_navigation` (`&.` -> `.`) | Pass `nil` as the receiver to prove `NoMethodError` is prevented. |
| `return_value_nil`, `method_body_nil`, `statement_deletion` | Assert the concrete return value or observable side effect (DB write, state change, raised error). |
| `method_swap`, `bang_method`, `chain_removal` | Use discriminating fixture data such as mixed matching and non-matching items, duplicates, untrimmed strings, or unsorted arrays. |
| `arithmetic_operator`, `compound_assignment` | Avoid inputs like `0`, `1`, or `2` where operators coincide (`2 + 2 == 2 * 2`); use non-trivial numbers. |
| `default_arg_nil` | Call the method omitting the optional parameter and assert default behavior. |
| `or_assign_to_assign` (`\|\|=` -> `=`) | Call when the variable or cache is already populated with a truthy value. |
| `rescue_body_raise`, `ensure_removal` | Trigger the rescued exception and assert recovery behavior or cleanup. |

4. **Re-verify in sub-second cycles** by targeting the exact line range or method:
   ```bash
   bundle exec hurui run app/models/order.rb:40-55
   bundle exec hurui run app/models/order.rb --target 'Order#discount'
   ```
5. **Diagnose genuine equivalent mutants** only after confirming no observable behavioral difference exists:
   - Prefer project-wide noise filters in `.hurui.yml` (`mutation.skip_sites: [logging, debug_output, error_messages, requires, heredocs]` or `mutation.disable_operators`).
   - For isolated equivalent mutants (such as an optimization fast-path whose result matches the slow-path, or a diagnostic helper), add a surgical `# hurui:disable` with an explicit reason (`-- reason`):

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
- `# evilution:disable` is also recognized for migration from `evilution`.

## Rails and ActiveRecord database isolation prerequisites

When `-j > 1` and `database.copy_workers: true` (the default), `hurui` provisions an isolated test database for every worker slot (`0..N-1`) and cleans up all clones on exit:

| Adapter | How `hurui` isolates workers | Required prerequisites and notes |
| --- | --- | --- |
| **SQLite** | Checkpoints WAL (`PRAGMA wal_checkpoint(TRUNCATE)`) and copies the DB file into an isolated temp directory per worker | No extra privileges; optional `--sqlite-tmp-dir DIR` |
| **PostgreSQL (`postgresql` / `postgis`)** | Terminates sessions on template DB (`pg_terminate_backend`), clones via `CREATE DATABASE ... TEMPLATE ...`, drops via `DROP DATABASE ... WITH (FORCE)` | Test DB user must have **`CREATEDB`** privilege; optional `--pg-maintenance-db NAME` (default: `postgres`, with `template1` fallback) |
| **MySQL (`mysql2` / `trilogy`)** | Clones table schemas, existing rows, views, and triggers per worker and drops clones on exit | Test DB user must have **`CREATE`** and **`DROP`** privileges. Stored routines and events are not cloned; for large pre-seeded or multi-DB apps, prefer `TEST_ENV_NUMBER` |
| **Multi-DB and pre-provisioned CI (`TEST_ENV_NUMBER`)** | Auto-detects `TEST_ENV_NUMBER` interpolation in `config/database.yml` and sets `TEST_ENV_NUMBER` per worker slot | Falls back to cloning from the primary test DB if worker DBs do not exist locally and `database.copy_workers: true`; pass `--no-copy-worker-databases` if CI pre-provisions all worker DBs |

## Programmatic API, Rake, Rails, and type definitions

```ruby
# Programmatic execution (Config.new does not read .hurui.yml)
report = Hurui.run(
  "app/models/order.rb",
  min_score: 0.85,
  mutation: { profile: :light }
)
report.passed? # => true or false

# Load .hurui.yml and derive an immutable config with overrides
config = Hurui::Config.load(min_score: 0.85).with(reporting: { suggest_tests: true })
report = Hurui.run(config, target_files: ["app/models/order.rb"])

# Rakefile integration (spawns an isolated Ruby subprocess by default)
require "hurui/rake_task"
Hurui::RakeTask.new(:hurui) do |task|
  task.options = ["--since", "origin/main", "--min-score", "0.85"]
end
```

- **Rails Railtie.** `Hurui::Railtie` registers `bundle exec rake hurui` automatically in Rails apps unless a `:hurui` task is already defined.
- **Sorbet and Tapioca.** `hurui` ships `rbi/hurui.rbi` (`# typed: strong`) in the gem package. Run `bin/tapioca gem hurui` to import strict signatures.
- **RBS and Steep.** `hurui` ships `sig/hurui.rbs` covering the public Ruby API.

## Exit codes and common pitfalls

- **Exit codes.** `0` passed (or 0 files matched `--since` or `--exclude`), `1` failed (below `min_score`, baseline failed, `--fail-fast` triggered, execution error, or all mutations unresolved), `2` CLI, config, missing-file, Git, or environment error, `130` interrupted (`SIGINT`).
- **Requirements.** Ruby `>= 3.3`, Linux or macOS (requires POSIX `fork`), RSpec (`rspec-core` `>= 3.12, < 4.0`; Minitest is not supported).
- **Static `def` only.** Dynamically generated `define_method` bodies are skipped.
- **Incremental cache invalidation.** `--incremental` hashes each method body, visibility, `# hurui:disable` operators, resolved specs, preload file, and active config and plugin files. After editing shared test helpers (`spec/support/**`), factories, or collaborators, run `bundle exec hurui cache clear`.
- **Single-process programmatic runs.** `Hurui.run` mutates process-global state (`RSpec.world`, `Coverage`, `$__hurui_m`, `$VERBOSE`, and `ENV["TEST_ENV_NUMBER"]`) and is not thread-safe. For repeated runs across different suites, prefer the CLI or `Hurui::RakeTask` (subprocess-isolated by default).
