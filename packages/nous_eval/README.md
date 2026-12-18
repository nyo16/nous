# Nous Eval

Measure how changes to a [Nous](https://hexdocs.pm/nous/) agent affect its answers and tool calls. Run a dataset, inspect the trace of a failing case, and compare a candidate with a saved baseline in CI.

## Installation

Add Eval to your application's `mix.exs` and run `mix deps.get`:

```elixir
defp deps do
  [
    {:nous, "~> 0.23.0"},
    {:nous_eval, "~> 0.23.0"}
  ]
end
```

If you used Eval in Nous 0.22, keep your `Nous.Eval` task modules, `config :nous` settings, store paths and baseline labels. The `mix nous.eval*`, `mix nous.profile.*` and `mix nous.optimize` commands now come from `nous_eval`. Applying an existing profile only needs core Nous.

## Compare two runs offline

In a Nous checkout, run `cd packages/nous_eval`, `export NOUS_LOCAL=1` and `mix deps.get`. In your own project, copy [examples/basic.exs](https://github.com/nyo16/nous/blob/master/packages/nous_eval/examples/basic.exs) to `examples/basic.exs`. This file defines a task with a scripted model, so no API key is needed. Load it in the same Mix invocation as the command:

```bash
mix do run --no-start examples/basic.exs + nous.eval --task Nous.Eval.Examples.Basic --k 3 --seed 1 --set-baseline weather-demo
mix do run --no-start examples/basic.exs + nous.eval --task Nous.Eval.Examples.Basic --k 3 --seed 1 --baseline weather-demo
```

The five cases run three times each. Change the tool description in `examples/basic.exs` to “Look up a city.” and repeat the second command. The weather cases now fail because the model no longer recognizes the tool. The comparison exits 1 for a regression, 0 for a pass and 2 for an operational error.

For your own compiled task, run `mix nous.eval --task MyApp.Evals.Refunds` directly. The CLI saves runs in `file:.nous/eval` by default. Keep that directory between CI jobs or select another store with `--store`.

| Feature | Additional dependency |
|---|---|
| File store | None |
| `Nous.Eval.Store.SQLite` (`sqlite:PATH`) | `{:nous_eval_sqlite, "~> 0.23.0"}` |
| `Nous.Eval.Store.DuckDB` (`duckdb:PATH`) or Parquet guard datasets | `{:nous_eval_duckdb, "~> 0.23.0"}` |

The adapters include their native drivers. The [Memory](https://hexdocs.pm/nous/memory.html#store-backends) and [Decisions](https://hexdocs.pm/nous/decisions.html#store-backends) adapters are separate.

## Guides

- [Evaluation](https://hexdocs.pm/nous_eval/evaluation.html): tasks, datasets, scoring, traces and CI gates
- [Simulated users](https://hexdocs.pm/nous_eval/eval_simulation.html): multi-turn conversations and end-state checks
- [Online evaluation](https://hexdocs.pm/nous_eval/online_eval.html): sampling, redaction and retention
- [Profiles and optimization](https://hexdocs.pm/nous_eval/profiles.html): improving and promoting an agent's instructions and tool descriptions
