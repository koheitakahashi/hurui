# Ruby API, Extensibility, Rake & Sorbet

## Programmatic Ruby API

```ruby
# Pure programmatic execution (Config.new has zero filesystem/Git/require side effects)
report = Hurui.run(
  "app/models/order.rb",
  min_score: 0.85,
  mutation: { disable_operators: [:symbol_literal] },
  on_progress: ->(done:, total:, result:) { warn "#{done}/#{total} (#{result.status})" }
)
puts format("Score: %.2f%% (%s)", report.score * 100, report.passed? ? "PASS" : "FAIL")

# Load .hurui.yml (and configured require: plugins) explicitly, then derive immutable overrides
config = Hurui::Config.load(min_score: 0.85).with(mutation: { profile: :light })
report = Hurui.run(config, target_files: ["app/models/order.rb"])
```

> **In-process execution note**: `Hurui.run` mutates process-global state (`RSpec.world`, `Coverage`, `$__hurui_m`, `$VERBOSE`, and `ENV["TEST_ENV_NUMBER"]`) and is not thread-safe. While added `$LOAD_PATH` entries, `Coverage` suspension, and context hooks are cleaned up on completion, prefer subprocess execution (CLI or `Hurui::RakeTask` with default `in_process = false`) when invoking Hurui repeatedly or from an existing application/test process.

---

## Custom Reporters, Operators & Integrations

Load custom extensions via `-r ./config/hurui_plugins.rb` or `require:` in `.hurui.yml`:

```ruby
class MyReporter < Hurui::Reporter::Base
  def structured? = true
  def render(report, color: false) = "score=#{report.score}\n"
end
Hurui.register_reporter(:custom, MyReporter)

Hurui.register_operator(
  :my_op,
  description: "Replace method body with nil",
  light: false,
  suggestion_hint: "Assert return value at %<location>s."
) do |def_node, ctx|
  ctx.emit_node(def_node.body, "nil", whole_body: true) if def_node.body
end
```

---

## Rake & Rails Integration

In Rails apps, `Hurui::Railtie` registers `bundle exec rake hurui` automatically (unless a `:hurui` task is already defined; configure defaults via `.hurui.yml`, clear with `Rake::Task[:hurui].clear`, or register a custom task name). If `hurui` is required before `rails` or with `require: false`, add `require "hurui/railtie"`.

For custom `Rakefile` tasks (spawns an isolated Ruby subprocess by default):

```ruby
require "hurui/rake_task"

Hurui::RakeTask.new(:hurui) do |t|
  t.options = ["--since", "origin/main", "--min-score", "0.85"]
end
```

---

## Sorbet (`sorbet-runtime`) Support

Tested with `sorbet-runtime` `~> 0.5` / `~> 0.6`:

- Preserves runtime `sig` wrappers during Mutant Schemata and fallback redefinitions.
- Safely handles `final!`, `sig(:final)`, `override`, `private sig`, singleton `sig`, and endless `sig` methods.
- Skips `sig { abstract... }` stubs.
- Mutates only the value expression inside `T.let`, `T.cast`, `T.assert_type!`, `T.bind`, `T.must`, and `T.unsafe`, and skips `T.absurd` and `T.reveal_type`.

---

## Public API & SemVer Policy

The following namespaces and entrypoints are marked `@api public` and typed in `sig/hurui.rbs`:

- **Entrypoints & Registries**: `Hurui.run`, `Hurui.subjects`, `Hurui.operators`, `Hurui.reporters`, `Hurui.integrations`, `Hurui.register_operator`, `Hurui.unregister_operator`, `Hurui.register_reporter`, `Hurui.unregister_reporter`, `Hurui.register_integration`, `Hurui.unregister_integration`
- **Errors**: `Hurui::Error`, `Hurui::ConfigurationError`, `Hurui::EnvironmentError`, `Hurui::UnsupportedPlatformError`, `Hurui::TargetNotFoundError`, `Hurui::GitError`
- **Core Classes**: `Hurui::Config`, `Hurui::Config::*`, `Hurui::ConfigLoader`, `Hurui::PluginLoader`, `Hurui::TargetResolver`, `Hurui::Subject`, `Hurui::Mutation`, `Hurui::MutationResult`, `Hurui::RunReport`, `Hurui::Runner`, `Hurui::CLI`, `Hurui::Cache`, `Hurui::RakeTask`, `Hurui::Railtie`
- **Extension Points**: `Hurui::Reporter::*`, `Hurui::Integration::*`, `Hurui::Mutator` (`Context`, `Operators`)

Domain submodules under `Hurui::Source::*`, `Hurui::Worker::*`, `Hurui::Schemata::*`, `Hurui::Runner::Planner`, and `Hurui::Support::*` are `@api private`.
