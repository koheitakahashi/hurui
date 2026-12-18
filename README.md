# hurui (ふるい)

**Fast, Pure-Ruby mutation testing for Ruby & Rails (RSpec), powered by Prism and Mutant Schemata.**

`hurui` (ふるい = sieve) is a clean-slate, zero-native-extension mutation testing gem built specifically for speed, Rails compatibility, and long-term maintainability:

- **100% Pure Ruby (Zero Rust/C build needed)** — works in any Ruby `>= 3.3` CI container or teammate laptop with plain `bundle install`.
- **Statement-Level Mutant Schemata** — compiles mutations into compact `case $__hurui_m` switches so switching mutations takes nanoseconds (zero `eval`, zero method-cache churn), with last-statement deletion promotion and parse-time local-variable safety guards.
- **Official `Example#run` In-Memory RSpec Replay** — loads spec files once, captures per-example line coverage & durations in a single pass (cooperating cleanly with `SimpleCov`), and executes covering examples via RSpec's official `Example#run` API (full compatibility with `rspec-rails`, `let`, `before`/`after`/`around`, `rspec-mocks`, `VCR`, `DatabaseCleaner`).
- **Persistent Multi-Core Zygote Worker Pool** — forks persistent workers with Copy-on-Write memory sharing, adaptive micro-batch IPC, OS process-group timeouts (`SIGTERM -> SIGKILL`), `$__hurui_m = 0` self-healing state-contamination recovery, and fork-safe `ActiveRecord` worker DB isolation for **SQLite, PostgreSQL, and MySQL (`mysql2` / `trilogy`)** (plus `TEST_ENV_NUMBER` support).
- **Full Core Feature Set & Reports** — `default` / `--strict` profiles, `--since <git-ref>`, `file:15-30` line targeting, `--target`, `--spec` / `spec_mappings` / `--fallback-full-suite`, `--skip-sites`, `--incremental` cache, `--probe-first`, `--fail-fast`, `--suggest-tests`, and `text` / `json` / `html` reporters.
- **First-Class Sorbet (`sorbet-runtime`) Support** — automatically preserves runtime `sig` wrappers during Schemata and fallback redefinitions, safely mutates `final!` / `sig(:final)` / `override` / `private sig` / singleton `sig` methods, skips `sig { abstract... }` stubs, and mutates only the value expression inside `T.let` / `T.cast` / `T.must` / `T.unsafe` / `T.assert_type!` (skipping `T.absurd`).

## Installation

Add to your `Gemfile`:

```ruby
group :development, :test do
  gem "hurui", github: "koheitakahashi/hurui"
end
```

## Usage

```bash
# Generate a starter .hurui.yml
bundle exec hurui init

# Run mutation testing on a file or directory
bundle exec hurui run app/models/order.rb

# PR diff mode: mutate only lines changed since origin/main
bundle exec hurui run --since origin/main --format json

# Line-range & method targeting
bundle exec hurui run app/models/order.rb:15-40
bundle exec hurui run app/models/order.rb --target 'Order#total'

# Explicit specs (e.g. non-matching spec names / request specs)
bundle exec hurui run app/models/order.rb --spec spec/models/order_spec.rb,spec/requests/checkout_spec.rb

# Strict mode + test suggestions + self-contained HTML report
bundle exec hurui run app/services/billing.rb --strict --suggest-tests --format html --output tmp/hurui.html

# Incremental caching & CI score gate
bundle exec hurui run app/services --incremental --min-score 0.85

# List extracted subjects
bundle exec hurui subjects app/models/order.rb
```

## Disabling Specific Methods

Add `# hurui:disable` on the `def` line or the line immediately above it:

```ruby
# hurui:disable
def debug_dump
  puts inspect
end
```

## Development

```bash
bundle exec rspec
```

## License

MIT License.
