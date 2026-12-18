# mix run /absolute/path/to/smoke.exs nous [nous_eval] [adapter apps ...]
# Pass every expected Nous application, including transitive dependencies.
Code.require_file("agent.exs", __DIR__)

alias Nous.{Decisions, KnowledgeBase, Memory}

apps = System.argv()

owners = [
  nous: [Nous, Nous.Profile, Memory.Store.ETS, Decisions.Store.ETS, KnowledgeBase.Store.ETS],
  nous_eval: [Nous.Eval, Nous.Eval.Store.File, Mix.Nous.CLI, Mix.Tasks.Nous.Profile.Check],
  nous_sqlite: [Memory.Store.SQLite],
  nous_duckdb: [Memory.Store.DuckDB, Decisions.Store.DuckDB],
  nous_eval_sqlite: [Nous.Eval.Store.SQLite],
  nous_eval_duckdb: [Nous.Eval.Store.DuckDB, Nous.Eval.Guard.Parquet]
]

true = "nous" in apps
[] = apps -- Enum.map(Keyword.keys(owners), &Atom.to_string/1)

for {app, modules} <- owners do
  if Atom.to_string(app) in apps do
    {:ok, _} = Application.ensure_all_started(app)

    for mod <- modules do
      {:module, ^mod} = Code.ensure_loaded(mod)
      ^app = Application.get_application(mod)
    end
  else
    {:error, :bad_name} = :code.lib_dir(app)
    for mod <- modules, do: {:error, :nofile} = Code.ensure_loaded(mod)
  end
end

for {driver, providers} <- [
      {Exqlite, ["nous_sqlite", "nous_eval_sqlite"]},
      {Duckdbex, ["nous_duckdb", "nous_eval_duckdb"]}
    ] do
  installed = Enum.any?(providers, &(&1 in apps))
  ^installed = Code.ensure_loaded?(driver)
end

:ok = Nous.ModelDispatcher.put_dispatcher(Compat.Agent)
{:ok, %{output: "ready"}} = Nous.Agent.run(Compat.Agent.applied(), "Status?")

for mod <- [Memory.Store.ETS, Memory.Store.SQLite, Memory.Store.DuckDB],
    Code.ensure_loaded?(mod) do
  {:ok, state} = mod.init([])
  entry = Memory.Entry.new(%{content: "orange", user_id: "alice"})
  {:ok, state} = mod.store(state, entry)
  {:ok, []} = mod.search_text(state, "orange", scope: %{user_id: "bob"})

  {:ok, [{%{content: "orange"}, _}]} =
    mod.search_text(state, "orange", scope: %{user_id: "alice"})
end

for mod <- [Decisions.Store.ETS, Decisions.Store.DuckDB], Code.ensure_loaded?(mod) do
  {:ok, state} = mod.init([])
  node = Decisions.Node.new(%{type: :goal, label: "Deliver"})
  {:ok, state} = mod.add_node(state, node)
  {:ok, [%{label: "Deliver"}]} = mod.query(state, :active_goals, [])
end

alias Nous.KnowledgeBase.Store.ETS, as: Wiki

{:ok, wiki} = Wiki.init([])
entry = KnowledgeBase.Entry.new(%{title: "Status", content: "Ready", kb_id: "alpha"})
{:ok, wiki} = Wiki.store_entry(wiki, entry)
{:ok, ^entry} = Wiki.fetch_entry_by_slug(wiki, entry.slug, kb_id: "alpha")
{:error, :not_found} = Wiki.fetch_entry_by_slug(wiki, entry.slug, kb_id: "beta")

if "nous_eval" in apps do
  Code.require_file("eval.exs", __DIR__)
  alias Mix.Nous.CLI

  run = Compat.Eval.capture()

  root =
    Path.join(System.tmp_dir!(), "nous-smoke-" <> Base.encode16(:crypto.strong_rand_bytes(8)))

  File.mkdir!(root)

  try do
    File.cd!(root, fn ->
      {:error, "unknown store kind" <> _} = CLI.open_store("unknown:db")

      stores = [
        {"nous_eval", nil, Nous.Eval.Store.File},
        {"nous_eval_sqlite", "sqlite:eval.sqlite", Nous.Eval.Store.SQLite},
        {"nous_eval_duckdb", "duckdb:eval.duckdb", Nous.Eval.Store.DuckDB}
      ]

      for {app, spec, _mod} <- stores, app not in apps do
        {:error, message} = CLI.open_store(spec)
        true = message =~ app
      end

      [] = File.ls!(root)

      for {app, spec, mod} <- stores, app in apps do
        :ok =
          CLI.with_store(spec, fn {^mod, state, _} ->
            {:ok, state} = mod.put_run(state, run)
            {:ok, _} = mod.put_baseline(state, "main", run.id)
            :ok
          end)

        {:ok, stored} =
          CLI.with_store(spec, fn {^mod, state, _} ->
            {:ok, %{run_id: id}} = mod.get_baseline(state, "main")
            mod.get_run(state, id)
          end)

        Compat.Eval.check(stored, run)
      end

      true = File.dir?(".nous/eval")
    end)
  after
    File.rm_rf!(root)
  end
end

IO.puts("smoke: #{Enum.join(apps, ", ")}")
