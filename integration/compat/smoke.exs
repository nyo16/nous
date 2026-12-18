# Run from a fresh consumer with none, sqlite, duckdb or both drivers.
Code.require_file("agent.exs", __DIR__)
Code.require_file("eval.exs", __DIR__)

alias Nous.{Decisions, KnowledgeBase, Memory}
alias Nous.Eval.Store
alias Mix.Nous.CLI
import ExUnit.Assertions

[drivers] = System.argv()
sqlite? = drivers in ["sqlite", "both"]
duckdb? = drivers in ["duckdb", "both"]

for {expected, modules} <- [
      {true,
       [
         Nous,
         Nous.Profile,
         Memory.Store.ETS,
         Decisions.Store.ETS,
         KnowledgeBase.Store.ETS,
         Nous.Eval,
         Store.File,
         CLI,
         Mix.Tasks.Nous.Profile.Check
       ]},
      {sqlite?, [Memory.Store.SQLite, Store.SQLite]},
      {duckdb?,
       [Memory.Store.DuckDB, Decisions.Store.DuckDB, Store.DuckDB, Nous.Eval.Guard.Parquet]}
    ],
    mod <- modules do
  ^expected = Code.ensure_loaded?(mod)
  if expected, do: assert(Application.get_application(mod) == :nous)
end

^sqlite? = Code.ensure_loaded?(Exqlite)
^duckdb? = Code.ensure_loaded?(Duckdbex)

:ok = Nous.ModelDispatcher.put_dispatcher(Compat.Agent)
{:ok, %{output: "ready"}} = Nous.Agent.run(Compat.Agent.applied(), "Status?")

for name <- [
      Nous.Eval.Supervisor,
      Nous.Eval.TaskSupervisor,
      Nous.Eval.Registry,
      Nous.Eval.Trace.Collector.TableOwner
    ] do
  assert Process.whereis(name) == nil
end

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

run = Compat.Eval.capture()
{:error, "unknown store kind" <> _} = CLI.open_store("unknown:db")

stores = [
  {true, nil, Store.File, nil},
  {sqlite?, "sqlite:eval.sqlite", Store.SQLite, ~s|{:exqlite, "~> 0.43"}|},
  {duckdb?, "duckdb:eval.duckdb", Store.DuckDB, ~s|{:duckdbex, "~> 0.7"}|}
]

# Missing drivers must be caught before creating files or spending model calls.
:ok =
  :telemetry.attach(
    :preflight,
    [:nous, :agent, :run, :start],
    fn _, _, _, pid -> send(pid, :agent_started) end,
    self()
  )

Mix.shell(Mix.Shell.Process)

for {false, spec, mod, dependency} <- stores do
  [_kind, path] = String.split(spec, ":", parts: 2)
  store = {mod, path: path}
  assert {:error, message} = CLI.open_store(spec)
  assert message =~ "Add #{dependency}"
  assert {:error, {:store, ^message}} = Nous.Eval.run(Compat.Eval, store: store)
  assert {:error, ^message} = Nous.Eval.Profiles.fetch(store, {:version, "support", 1})

  for {task, opts} <- [
        {Mix.Tasks.Nous.Eval, []},
        {Mix.Tasks.Nous.Optimize, ["--reflector", "openai:gpt-4o-mini", "--budget-calls", "10"]}
      ] do
    args = ["--task", "Compat.Eval", "--store", spec] ++ opts
    assert {:shutdown, 2} = catch_exit(task.run(args))
    assert_received {:mix_shell, :error, [error]}
    assert error =~ message
  end

  refute File.exists?(path)
end

refute_received :agent_started
:ok = :telemetry.detach(:preflight)
Mix.shell(Mix.Shell.IO)

unless duckdb? do
  assert {:error, reason} =
           Nous.Eval.Guard.Fetch.run("deepset/prompt-injections",
             cache_dir: "cache",
             http: fn _, _, _ -> raise "unexpected download" end
           )

  assert reason =~ "Add {:duckdbex,"
  refute File.exists?("cache")
end

# Run in the consumer's disposable working directory.
for {true, spec, mod, _} <- stores do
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
IO.puts("smoke: #{drivers}")
