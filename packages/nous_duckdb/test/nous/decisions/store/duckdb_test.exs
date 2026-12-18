defmodule Nous.Decisions.Store.DuckDBConformanceTest do
  use Nous.Decisions.Store.Conformance, store: Nous.Decisions.Store.DuckDB, tag: :duckdb

  setup %{state: state} do
    on_exit(fn ->
      Duckdbex.release(state.conn)
      Duckdbex.release(state.db)
    end)
  end
end

defmodule Nous.Decisions.Store.DuckDBTest do
  use ExUnit.Case, async: true

  @moduletag :duckdb

  alias Nous.Decisions.{Node, Edge}
  alias Nous.Decisions.Store.DuckDB

  setup do
    {:ok, state} = DuckDB.init([])
    %{state: state}
  end

  describe "init/1" do
    @tag :tmp_dir
    test "creates private database files", %{tmp_dir: root} do
      path = Path.join(root, "private/graph.duckdb")
      assert {:ok, state} = DuckDB.init(path: path)
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
      assert Bitwise.band(File.stat!(Path.dirname(path)).mode, 0o777) == 0o700
      Duckdbex.release(state.conn)
      Duckdbex.release(state.db)
    end

    test "creates an in-memory database" do
      {:ok, state} = DuckDB.init([])
      assert is_map(state)
      assert Map.has_key?(state, :db)
      assert Map.has_key?(state, :conn)
    end
  end

  describe "update_node/3 field allowlist (#86)" do
    defp rows(state) do
      {:ok, ref} =
        Duckdbex.query(state.conn, "SELECT id, status, label FROM decision_nodes ORDER BY id")

      Duckdbex.fetch_all(ref)
    end

    test "crafted string key raises and leaves every row unchanged", %{state: state} do
      n1 = Node.new(%{type: :goal, label: "A"})
      n2 = Node.new(%{type: :goal, label: "B"})
      {:ok, state} = DuckDB.add_node(state, n1)
      {:ok, state} = DuckDB.add_node(state, n2)
      before = rows(state)

      assert_raise ArgumentError, fn ->
        DuckDB.update_node(state, n1.id, %{
          "status = $2 WHERE id <> $3 OR id = $3 --" => 1
        })
      end

      assert rows(state) == before
      assert Enum.all?(before, fn [_, status, _] -> status == "active" end)
    end

    test "unknown atom key and :id raise without writing", %{state: state} do
      node = Node.new(%{type: :goal, label: "A"})
      {:ok, state} = DuckDB.add_node(state, node)
      before = rows(state)

      assert_raise ArgumentError, fn -> DuckDB.update_node(state, node.id, %{bogus: 1}) end
      assert_raise ArgumentError, fn -> DuckDB.update_node(state, node.id, %{id: "x"}) end

      assert_raise ArgumentError, fn ->
        DuckDB.update_node(state, node.id, %{"label" => "x"})
      end

      assert rows(state) == before
    end

    test "every allowed field round-trips", %{state: state} do
      node = Node.new(%{type: :goal, label: "A"})
      {:ok, state} = DuckDB.add_node(state, node)
      created = ~U[2020-01-02 03:04:05Z]

      {:ok, state} =
        DuckDB.update_node(state, node.id, %{
          type: :decision,
          label: "B",
          status: :completed,
          confidence: 0.25,
          rationale: "why",
          metadata: %{k: "v"},
          created_at: created,
          updated_at: created
        })

      {:ok, got} = DuckDB.get_node(state, node.id)
      assert got.type == :decision
      assert got.label == "B"
      assert got.status == :completed
      assert got.confidence == 0.25
      assert got.rationale == "why"
      assert got.metadata == %{k: "v"}
      assert DateTime.compare(got.created_at, created) == :eq
      assert DateTime.compare(got.updated_at, created) == :gt
    end
  end

  describe "query/3 :path_between" do
    test "handles cycles and diamond lattices without exponential blowup", %{state: state} do
      # 12-layer diamond lattice (2^12 = 4096 simple paths across 26 nodes) plus a back-edge cycle.
      start = Node.new(%{type: :goal, label: "start"})
      {:ok, state} = DuckDB.add_node(state, start)

      {state, prev_layer, all_ids} =
        Enum.reduce(1..12, {state, [start.id], [start.id]}, fn layer, {st, prev, ids} ->
          left = Node.new(%{type: :option, label: "L#{layer}"})
          right = Node.new(%{type: :option, label: "R#{layer}"})
          {:ok, st} = DuckDB.add_node(st, left)
          {:ok, st} = DuckDB.add_node(st, right)

          st =
            for src <- prev, dst <- [left.id, right.id], reduce: st do
              acc ->
                {:ok, acc} =
                  DuckDB.add_edge(
                    acc,
                    Edge.new(%{from_id: src, to_id: dst, edge_type: :leads_to})
                  )

                acc
            end

          {st, [left.id, right.id], [left.id, right.id | ids]}
        end)

      finish = Node.new(%{type: :outcome, label: "finish"})
      {:ok, state} = DuckDB.add_node(state, finish)

      state =
        Enum.reduce(prev_layer, state, fn src, acc ->
          {:ok, acc} =
            DuckDB.add_edge(
              acc,
              Edge.new(%{from_id: src, to_id: finish.id, edge_type: :leads_to})
            )

          acc
        end)

      # Cycle back to start.
      {:ok, state} =
        DuckDB.add_edge(
          state,
          Edge.new(%{from_id: finish.id, to_id: start.id, edge_type: :leads_to})
        )

      {:ok, desc} = DuckDB.query(state, :descendants, node_id: start.id)
      assert length(desc) == length(all_ids)
      assert finish.id in Enum.map(desc, & &1.id)
      refute start.id in Enum.map(desc, & &1.id)

      {:ok, anc} = DuckDB.query(state, :ancestors, node_id: finish.id)
      assert length(anc) == length(all_ids)
      assert start.id in Enum.map(anc, & &1.id)

      # Same-node path returns the node itself; unreachable returns [].
      {:ok, self_path} = DuckDB.query(state, :path_between, from_id: start.id, to_id: start.id)
      assert Enum.map(self_path, & &1.id) == [start.id]

      # Shortest path across a diamond sub-lattice within @max_path_hops.
      layer5 = Enum.find(desc, &(&1.label == "L5"))
      {:ok, mid_path} = DuckDB.query(state, :path_between, from_id: start.id, to_id: layer5.id)
      assert length(mid_path) == 6
      assert hd(mid_path).id == start.id
      assert List.last(mid_path).id == layer5.id

      orphan = Node.new(%{type: :observation, label: "orphan"})
      {:ok, state} = DuckDB.add_node(state, orphan)
      assert {:ok, []} = DuckDB.query(state, :path_between, from_id: start.id, to_id: orphan.id)
    end
  end
end
