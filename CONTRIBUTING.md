# Contributing to hurui

Thanks for your interest in contributing to `hurui`!

## Design Principles

- **Pure Ruby, zero native extensions**: `prism` is the sole runtime dependency (Ruby `>= 3.3`, Linux and macOS). Avoid adding runtime dependencies or native build steps.
- **Semantic precision in mutations**: Preserve lexical `Module.nesting`, method visibility (`public`/`private`/`protected`/`module_function`), singleton methods, `ActiveSupport::Concern` `class_methods`, and Sorbet (`sorbet-runtime`) `sig` wrappers across both Mutant Schemata and fallback redefinitions.
- **Fork-safe, deterministic execution**: Keep persistent Zygote workers, ActiveRecord database isolation, and RSpec `Example#run` replay deterministic and self-healing under timeouts or state contamination.
- **Types stay in sync**: Update `sig/hurui.rbs` whenever public classes, modules, or method signatures change.

## Local Setup

Requirements:
- Ruby `>= 3.3.0` (CI tests Ruby `3.3`, `3.4`, and `4.0` on Ubuntu and macOS)
- Bundler and Git

Install dependencies:

```bash
bundle install
```

## Running Checks Locally

Run the full default check suite (`spec`, `rubocop`, and `rbs`):

```bash
bundle exec rake
```

Or run individual checks:

```bash
# RSpec test suite
bundle exec rspec

# RuboCop (including custom Hurui cops)
bundle exec rubocop

# RBS signature validation
bundle exec rbs -I sig validate

# Gem packaging smoke check
gem build hurui.gemspec
```

You can also dogfood `hurui` against your own branch changes:

```bash
bundle exec hurui run --since origin/main
```

## Coding Style & Custom RuboCop Cops

This repository enforces RuboCop with two custom cops defined under `rubocop/cop/hurui/`:

- **`Hurui/NoSingleCharVariable`**: Forbids single-character local, instance, class, and parameter variable names (except the `_` discard placeholder). Use descriptive names so code remains self-documenting.
- **`Hurui/NoInlineComments`**: Forbids inline code comments inside method bodies or alongside expressions. Only shebangs (`#!`), Ruby magic comments (`# frozen_string_literal: true`, etc.), RuboCop directives, and YARD/RubyDoc documentation comments immediately preceding a class, module, method, or constant definition are permitted.

## Commit & Pull Request Guidelines

- Keep each pull request focused on a single logical change; split unrelated cleanups into separate PRs.
- Write concise, descriptive commit messages explaining *why* a change is needed.
- Add or update unit/integration specs under `spec/` covering new behavior, edge cases, or bug fixes.
- Update `sig/hurui.rbs`, `README.md`, and `CHANGELOG.md` when changing public APIs, CLI flags, or user-facing behavior.
- Ensure all checks pass before requesting review:
  - [ ] `bundle exec rspec` passes
  - [ ] `bundle exec rubocop` passes with 0 offenses (including `Hurui/NoSingleCharVariable` and `Hurui/NoInlineComments`)
  - [ ] `bundle exec rbs -I sig validate` passes
  - [ ] `gem build hurui.gemspec` succeeds
