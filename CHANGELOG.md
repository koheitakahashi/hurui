# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - Unreleased

### Added
- **Pure-Ruby Mutation Testing Engine**: Zero native extensions; `prism` is the sole runtime dependency (Ruby `>= 3.3`).
- **Prism AST Subject Extraction & Mutator**:
  - `default` (thorough) and `--light` (low-noise subset) profiles.
  - Line-range targeting (`file.rb:15-30`), `--since <git-ref>` PR diff mode, `--target` subject filtering, `--skip-sites` (including `heredocs`), `--probe-first`, and `# hurui:disable` inline annotations.
  - Full preservation of lexical `Module.nesting`, `public`/`private`/`protected`/`module_function` visibility, singleton methods, and `ActiveSupport::Concern` `class_methods`.
- **Statement-Level Mutant Schemata**:
  - Compiles mutations into `case $__hurui_m` switches for nanosecond switching without per-mutation `eval`.
  - Promotes last-statement deletions to whole-body switches and routes sole local-variable-drop mutations to `DefFallback` to preserve exact Ruby semantics.
- **Official `Example#run` In-Memory RSpec Replay**:
  - Single-pass per-example line coverage (cooperating cleanly with `SimpleCov`) and duration-sorted fail-fast execution.
  - Isolated forked baseline execution to keep the Zygote parent free of non-fork-safe C-library thread pools (e.g. `libvips`).
  - Proper RSpec `before(:all)` / `after(:all)` context lifecycle, `@ivar` propagation, and `shared_examples` / `it_behaves_like` resolution.
- **Persistent Multi-Core Zygote Worker Pool & 3-DB Isolation**:
  - Copy-on-Write worker reuse, adaptive micro-batch IPC, `$__hurui_m = 0` self-healing contamination recovery, and OS process-group timeouts (`SIGTERM -> SIGKILL`).
  - Automatic per-worker ActiveRecord database isolation for **SQLite** (with WAL checkpointing & Rails Engine / DummyApp support), **PostgreSQL**, and **MySQL (`mysql2` / `trilogy`)**.
- **First-Class Sorbet (`sorbet-runtime`) Support**:
  - Transparently preserves `sig` runtime wrappers during Schemata and fallback redefinitions, safely bypasses `final!` / `sig(:final)` / `override` hooks, skips `sig { abstract... }`, and mutates only value expressions inside `T.let` / `T.cast` / `T.must` / `T.unsafe` / `T.assert_type!`.
- **Public Ruby API, Rake Task, Railtie & Extensibility**:
  - `Hurui.run` (with `on_progress:` / `listener:` / `isolation:` hooks), `Hurui.subjects`, `Hurui.operators`, `Hurui.reporters`, `Hurui.integrations`, `Hurui.register_reporter`, `Hurui.register_operator` (with `description:`, `light:`, `suggestion_hint:` metadata), `Hurui.register_integration`, `Hurui::PluginLoader`, pure/structured `Hurui::Config` (`mutation`, `specs`, `reporting`, `timeout`, `database`, `cache`), immutable `Hurui::Subject` and `Hurui::RunReport` (with `#diff_for` and unified `#to_h` / JSON schema), `Hurui::Reporter::Base#render(report, color: false)`, `Hurui::Integration::Base`, subprocess-isolated `Hurui::RakeTask`, `Hurui::Railtie`, and validated + runtime-tested RBS signatures (`sig/hurui.rbs` via `rbs:test`).
  - Domain-structured internal architecture (`Hurui::Runner::Planner`, `Hurui::Source::*`, `Hurui::Worker::*`, `Hurui::Schemata::*`, `Hurui::Integration::Rspec::*`, `Hurui::Support::*`), ERB-templated HTML reporter, PITest/Stryker-aligned timeout scoring, IPC frame bounds, and `rspec-core` runtime version checks.
- **CLI, Incremental Cache & Reporters**:
  - `hurui run`, `hurui subjects`, `hurui operators`, `hurui init [--force] [--output]`, `hurui cache clear|prune`, `hurui version`, `hurui help [command]`.
  - Strict `.hurui.yml` validation (with YAML anchor support), `--incremental` relative-offset digest cache with auto-pruning, `--min-score` CI gate, `--fail-fast`, `--suggest-tests`, `--exclude`, `-c` / `--config`, ANSI color (`--[no-]color`, `NO_COLOR`), multi-format `-f FMT[:FILE]` reporting, and `text` / `json` / `html` / `github` reporters.
