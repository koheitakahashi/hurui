# Benchmarks & Fault Detection Power

## Performance Benchmarks

Measured on **Apple M4 Pro** (14 cores, macOS 26.6.2) with **Ruby 3.4.13** (`+PRISM [arm64-darwin25]`), comparing **`hurui 0.1.0`** against the top 3 Ruby mutation testing gems by GitHub stars:

- **`mutant 0.17.1`** (`mutant-rspec 0.17.1`)
- **`mutineer 1.12.0`**
- **`evilution 1.6.1`**

### Methodology

- Every tool (including `hurui`) was invoked via `bundle exec` inside its own isolated Gemfile and a fresh temporary directory per iteration (eliminating cross-run coverage cache or SQLite WAL contamination).
- Matched parallelism (`-j 4`), 1 discarded warmup run, reporting **median end-to-end CLI wall time** across 3 measured runs (including Bundler, boot, parsing, baseline, execution, and reporting; **0 errors** across all runs).
- Standard fastest CLI configurations per tool:
  - `hurui`: `bundle exec hurui run <targets> [--light] -j 4 --no-progress --format json`
  - `evilution`: `bundle exec evilution run <targets> --preload spec/spec_helper.rb --example-targeting coverage --killer-first -j 4 --no-progress --format json`
  - `mutant`: `bundle exec mutant run --integration rspec --usage opensource -j 4 <args>`
  - `mutineer`: `bundle exec mutineer run <targets> --test <spec>... --framework rspec --boot spec/spec_helper.rb --strategy redefine --jobs 4 --format json`

> **Note on mutation counts vs. engine speed (`mut/s`)**: Like `PITest`, `cargo-mutants`, and `Stryker`, `hurui` uses a curated high-signal operator set (36 built-in; 31 in `--light`), whereas `mutant` and `evilution` generate ~2.4–2.7× more exhaustive AST permutations (including equivalent/low-signal swaps like `==` → `.equal?` or `[]` → `.fetch`) and `mutineer` uses a much smaller operator set (~5–6× fewer mutations). Because total mutation counts differ across tools, **Wall Throughput (`mut/s`)** and **Engine Speedup (`mut/s`)** are the fair apples-to-apples measure of raw engine speed.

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

### Why Is Hurui 3.4×–29× Faster per Mutation?

`mutant` and `evilution` fork a fresh process (and re-apply AST mutations) per mutation. `hurui` compiles mutations into a single Prism-generated Mutant Schemata switch (`case $__hurui_m`) and dispatches batches over persistent Copy-on-Write Zygote workers using RSpec's official `Example#run` API (with isolated per-worker SQLite/PostgreSQL/MySQL databases on ActiveRecord workloads). On the small 2-model ActiveRecord benchmark, ~0.4s of `hurui`'s 0.61s wall time is one-time ActiveRecord boot and baseline coverage; on larger Rails test runs, per-mutation throughput scales further as startup amortizes.

---

## Fault Detection Power & Triage Signal

To verify that generating ~2.4× fewer mutations does not sacrifice real-world bug detection, we evaluated all four tools across two studies:

1. **24 Seeded Weak-Test Gaps (100% line coverage, 0 baseline failures)** — realistic missing assertions covering boundary comparisons (`>=`/`>`, `<`/`<=`), equality (`==`), compound booleans (`&&`/`||`), negated guards (`unless`), arithmetic, numeric/string/symbol/boolean literals, fallback (`||`), safe navigation (`&.`), collection swaps (`any?`/`all?`), range inclusivity (`..`/`...`), collaborator side effects, early returns, `rescue`, regex anchors (`\A`/`\z`), hash return contents, `if`/`elsif`/`else`, query ordering (`.order`), `max`/`min`, default keyword arguments, and rounding (`round`/`to_f`).
2. **Method-Level Survivor Recall** on `single_model` (9 methods with survivors in `mutant`) and `multi_service` (23 methods with survivors in `mutant`).

| Tool | 24 Seeded Gaps Detected | Seeded Mutations | Triage Noise (Survivors / Gap) | Method Recall vs `mutant` (`single_model` + `multi_service`) |
| --- | ---: | ---: | ---: | ---: |
| **`hurui` (default)** | **24 / 24 (100.0%)** | **187** | **3.08** | **32 / 32 (100.0%)** |
| **`hurui --light`** | **24 / 24 (100.0%)** | **139** | **2.50** | **31 / 32 (96.9%)** |
| `evilution` | 24 / 24 (100.0%) | 409 | 5.13 | 32 / 32 (100.0%) |
| `mutant` (`opensource`) | 23 / 24 (95.8%) | 499 | 5.26 | 32 / 32 (baseline) |
| `mutineer` | 9 / 24 (37.5%) | 23 | 1.11 | 14 / 32 (43.8%) |
