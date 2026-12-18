# Run in three fresh VMs: 0.22.0 seed DIR, current archive upgrade COPY,
# then 0.22.0 rollback COPY. Never run against a user's data directory.
Code.require_file("agent.exs", __DIR__)
Code.require_file("eval.exs", __DIR__)

defmodule Compat.Migration do
  alias Exqlite.Sqlite3
  alias Nous.Decisions.{Edge, Node, Store.DuckDB}
  alias Nous.Eval.Store
  alias Nous.Memory

  @at ~U[2026-01-01 00:00:00.000000Z]

  def run(phase, dir) do
    {:ok, _} = Application.ensure_all_started(:nous)
    {:ok, _} = Application.ensure_all_started(:exqlite)
    {:ok, _} = Application.ensure_all_started(:duckdbex)

    case phase do
      "seed" ->
        ~c"0.22.0" = Application.spec(:nous, :vsn)
        File.mkdir!(dir)

      "upgrade" ->
        true = Version.match?(to_string(Application.spec(:nous, :vsn)), ">= 0.24.0")

      "rollback" ->
        ~c"0.22.0" = Application.spec(:nous, :vsn)
    end

    run = %{Compat.Eval.capture() | started_at: @at, finished_at: DateTime.add(@at, 1)}
    Compat.Eval.check(run, run)
    legacy_embeddings(phase, Path.join(dir, "legacy.sqlite"))
    memory(phase, Memory.Store.SQLite, Path.join(dir, "memory.sqlite"))
    memory(phase, Memory.Store.DuckDB, Path.join(dir, "memory.duckdb"))
    graph(phase, Path.join(dir, "decisions.duckdb"))
    eval(phase, run, Store.File, root: Path.join(dir, "eval"))
    eval(phase, run, Store.SQLite, path: Path.join(dir, "eval.sqlite"))
    eval(phase, run, Store.DuckDB, path: Path.join(dir, "eval.duckdb"))
    IO.puts("#{phase}: Nous #{Application.spec(:nous, :vsn)} #{run.fingerprint["id"]}")
  end

  # A pre-packed-vector database. Leave the first migration to the split adapter.
  defp legacy_embeddings("seed", path) do
    {:ok, conn} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(conn, """
      CREATE TABLE memories (
        id TEXT PRIMARY KEY, content TEXT, embedding BLOB, agent_id TEXT, user_id TEXT,
        session_id TEXT, created_at TEXT, updated_at TEXT
      );
      CREATE VIRTUAL TABLE memories_fts USING fts5(id UNINDEXED, content);
      INSERT INTO memories(id, content, embedding) VALUES ('old', 'archive', '[1.0,0.0]');
      INSERT INTO memories_fts(id, content) VALUES ('old', 'archive');
      """)

    :ok = Sqlite3.close(conn)
  end

  defp legacy_embeddings(_, path) do
    {:ok, conn} = Memory.Store.SQLite.init(path: path)
    {:ok, [{%{id: "old"}, 1.0}]} = Memory.Store.SQLite.search_vector(conn, [1.0, 0.0], [])
    {:ok, stmt} = Sqlite3.prepare(conn, "SELECT typeof(embedding) FROM memories")
    {:row, ["blob"]} = Sqlite3.step(conn, stmt)
    :ok = Sqlite3.release(conn, stmt)
    :ok = Sqlite3.close(conn)
  end

  defp memory(phase, mod, path) do
    {:ok, state} = mod.init(path: path)

    try do
      if phase == "seed" do
        for {id, user, vector} <- [
              {"far", "alice", [0.0, 1.0]},
              {"hidden", "bob", [1.0, 0.0]},
              {"near", "alice", [1.0, 0.0]}
            ] do
          entry =
            Memory.Entry.new(%{
              id: id,
              user_id: user,
              embedding: vector,
              content: "entry #{id}",
              created_at: @at
            })

          {:ok, _} = mod.store(state, entry)
        end
      end

      opts = [scope: %{user_id: "alice"}]

      {:ok, [{%{id: "near", created_at: @at}, near}, {%{id: "far"}, far}]} =
        mod.search_vector(state, [1.0, 0.0], opts)

      true = near > far
      {:ok, []} = mod.search_text(state, "hidden", opts)
      {:ok, [{%{id: "hidden"}, _}]} = mod.search_text(state, "hidden", scope: %{user_id: "bob"})

      if phase == "upgrade" do
        {:ok, _} = mod.update(state, "near", %{content: "revised"})
      end

      term = if phase == "seed", do: "near", else: "revised"
      {:ok, [{%{id: "near"}, _}]} = mod.search_text(state, term, opts)
    after
      if mod == Memory.Store.SQLite, do: Sqlite3.close(state), else: close_duck(state)
    end
  end

  defp graph(phase, path) do
    {:ok, state} = DuckDB.init(path: path)

    try do
      if phase == "seed" do
        goal = Node.new(%{id: "goal", type: :goal, label: "Deliver"})
        choice = Node.new(%{id: "choice", type: :decision, label: "Ship", confidence: 0.75})
        edge = Edge.new(%{from_id: goal.id, to_id: choice.id, edge_type: :leads_to})
        {:ok, _} = DuckDB.add_node(state, goal)
        {:ok, _} = DuckDB.add_node(state, choice)
        {:ok, _} = DuckDB.add_edge(state, edge)
      end

      {:ok, [%{id: "choice", confidence: 0.75}]} =
        DuckDB.query(state, :descendants, node_id: "goal")

      if phase == "upgrade" do
        {:ok, _} = DuckDB.update_node(state, "goal", %{status: :completed})
      end

      status = if phase == "seed", do: :active, else: :completed
      {:ok, %{status: ^status}} = DuckDB.get_node(state, "goal")
    after
      close_duck(state)
    end
  end

  defp close_duck(state) do
    Duckdbex.release(state.conn)
    Duckdbex.release(state.db)
  end

  defp eval(phase, run, mod, opts) do
    {:ok, state} = mod.init(opts)

    try do
      state = advance(phase, run, mod, state)
      {:ok, stored} = mod.get_run(state, "old")
      "0.22.0" = stored.fingerprint["nous_version"]
      Compat.Eval.check(stored, run)
      profile = %{Compat.Agent.seal() | version: 1}
      {:ok, ^profile} = mod.get_profile(state, {:label, "offline", "main"})
      {:ok, history} = mod.list_baselines(state, "main")
      {:ok, summaries} = mod.list_runs(state, task: run.task)

      if phase == "seed" do
        [%{id: "old"}, %{id: "expired"}] = summaries
        [%{run_id: "old"}] = history
      else
        [%{id: "new"}, %{id: "old"}] = summaries
        [%{run_id: "new"}, %{run_id: "old"}] = history
        {:ok, %{run_id: "new"}} = mod.get_baseline(state, "main")
        {:ok, current} = mod.get_run(state, "new")
        true = Version.match?(current.fingerprint["nous_version"], ">= 0.24.0")
        Compat.Eval.check(current, run)
        {:error, :not_found} = mod.get_run(state, "expired")
        revised = %{revision() | version: 2}
        {:ok, ^revised} = mod.get_profile(state, {:version, "offline", 2})
      end
    after
      if function_exported?(mod, :close, 1), do: mod.close(state)
    end
  end

  defp revision do
    {:ok, draft} =
      Nous.Profile.from_map(%{
        "nous_profile" => 1,
        "name" => "offline",
        "components" => %{"instructions" => "Answer briefly and politely."}
      })

    {:ok, profile} = Nous.Profile.seal(draft, Compat.Agent.base())
    profile
  end

  defp named(run, id), do: %{run | id: id, summary: Map.put(run.summary, "run_id", id)}

  defp advance("seed", run, mod, state) do
    {:ok, stored, state} = mod.put_profile(state, Compat.Agent.seal())
    {:ok, state} = mod.put_profile_label(state, stored.name, "main", stored.id)
    expired = %{named(run, "expired") | started_at: DateTime.add(@at, -1)}
    {:ok, state} = mod.put_run(state, expired)
    {:ok, state} = mod.put_run(state, named(run, "old"))
    {:ok, state} = mod.put_baseline(state, "main", "old")
    state
  end

  defp advance("upgrade", run, mod, state) do
    {:ok, %{run_id: "old"}} = mod.get_baseline(state, "main")
    {:error, :already_exists} = mod.put_run(state, %{run | id: "old", samples: []})
    {:ok, 1, state} = mod.delete_runs_before(state, run.task, @at)
    {:ok, _, state} = mod.put_profile(state, revision())
    {:ok, state} = mod.put_run(state, named(run, "new"))
    {:ok, state} = mod.put_baseline(state, "main", "new")
    state
  end

  defp advance("rollback", _run, _mod, state), do: state
end

[phase, dir] = System.argv()
Compat.Migration.run(phase, dir)
