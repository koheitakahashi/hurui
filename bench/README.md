# Hurui Benchmarks

Self-contained, reproducible end-to-end CLI benchmarks for `hurui`.

Each run generates clean synthetic RSpec workloads in a temporary directory (`Dir.mktmpdir`), executes `hurui` (`default` and `--light` profiles) as a real CLI subprocess, measures end-to-end wall time (boot, Prism parsing, baseline coverage, Mutant Schemata execution, and JSON reporting), and cleans up automatically on exit.

## Workloads

1. **`single_model`** — Pure-Ruby `OrderPricing` domain model (10 methods, boundary-heavy pricing/discount/shipping/tax logic + RSpec suite).
2. **`multi_service`** — Pure-Ruby `Billing::*` multi-class suite (8 collaborating service classes + 8 spec files).
3. **`activerecord`** — ActiveRecord + SQLite transactional workload (`SubscriptionAccount` & `BillingInvoice` models with SQLite WAL + transactional RSpec rollback). Automatically runs when `activerecord` and `sqlite3` are installed, and is skipped gracefully otherwise.

## Quick Start

```bash
# Run all available workloads (1 warmup + 3 measured runs, -j 4)
bundle exec ruby bench/run.rb

# Fast sanity check (~1s: single_model, 0 warmup, 1 run)
bundle exec ruby bench/run.rb --quick

# Customize parallelism, iterations, workload selection, or JSON output
bundle exec ruby bench/run.rb -j 4 --warmup 1 --runs 3 --workload single_model --workload multi_service --json tmp/bench.json
```

## Optional Comparisons (`evilution`, `mutant`, ActiveRecord)

- **ActiveRecord + SQLite workload**: Install `activerecord` and `sqlite3` (or run under a Gemfile that includes `hurui`, `rspec`, `activerecord`, and `sqlite3`) to automatically enable the `activerecord` workload.
- **Comparing against `evilution` or `mutant`**:
  - If `evilution` and/or `mutant` (`mutant-rspec`) are installed on your `PATH`, pass `--compare` to benchmark them on the exact same generated workloads with matched `-j` parallelism.
  - Because `evilution` and `mutant` may pin incompatible dependency versions, you can also run them from separate Bundler Gemfiles:

```bash
bundle exec ruby bench/run.rb \
  --evilution-gemfile path/to/env_evilution/Gemfile \
  --mutant-gemfile path/to/env_mutant/Gemfile
```

## Methodology

- **End-to-end CLI wall time**: Measured with `Process.clock_gettime(Process::CLOCK_MONOTONIC)` around each full subprocess invocation.
- **Statistic**: Median across measured runs after discarding warmup runs.
- **Throughput (`mut/s`)**: Computed as `total_mutations / median_wall_s`. Because different tools generate different mutation counts for the same source code, compare **Wall Throughput (`mut/s`)** alongside total wall time.
