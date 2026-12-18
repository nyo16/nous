[root] = System.argv()
apps = ~w(nous nous_eval nous_sqlite nous_duckdb nous_eval_sqlite nous_eval_duckdb)a

for app <- apps do
  {:ok, _} = Application.ensure_all_started(app)
end

modules = Enum.flat_map(apps, &Application.spec(&1, :modules))
[] = modules -- Enum.uniq(modules)

for mod <- [
      Nous.Tool.Testing,
      Nous.Memory.Store.Conformance,
      Nous.Eval.Store.Conformance,
      Nous.Eval.Examples.Basic
    ] do
  false = Code.ensure_loaded?(mod)
end

File.cd!(root)
ExUnit.start()

for app <- [:nous, :nous_eval],
    file <- Path.wildcard(Application.app_dir(app, "priv/test_support/*.exs")) do
  Code.require_file(file)
end

Code.require_file("test/support/doc_snippets.ex")
Code.require_file("packages/nous_eval/examples/basic.exs")
Code.require_file("integration/consumer/api_reference_test.exs")
