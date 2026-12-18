defmodule Nous.Decisions.Store.ETSConformanceTest do
  use Nous.Decisions.Store.Conformance, store: Nous.Decisions.Store.ETS
end

defmodule Nous.Decisions.Store.ETSTest do
  use ExUnit.Case, async: true

  alias Nous.Decisions.{Node, Edge}
  alias Nous.Decisions.Store.ETS

  setup do
    {:ok, state} = ETS.init([])
    %{state: state}
  end

  describe "init/1" do
    test "creates node and edge tables" do
      {:ok, state} = ETS.init([])
      assert is_reference(state.nodes)
      assert is_reference(state.edges)

      # Both tables are read-dominated (adjacency rebuild + a lookup per
      # visited neighbour), so they opt into read_concurrency.
      assert :ets.info(state.nodes, :read_concurrency) == true
      assert :ets.info(state.edges, :read_concurrency) == true
    end
  end

  describe "update_node/3 field allowlist (#86)" do
    test "unknown, string, and crafted keys raise and leave the node unchanged", %{state: state} do
      node = Node.new(%{type: :goal, label: "A"})
      {:ok, state} = ETS.add_node(state, node)

      for updates <- [
            %{"status = $2 WHERE id <> $3 OR id = $3 --" => 1},
            %{"label" => "x"},
            %{bogus: 1},
            %{id: "other"}
          ] do
        assert_raise ArgumentError, fn -> ETS.update_node(state, node.id, updates) end
      end

      assert {:ok, ^node} = ETS.get_node(state, node.id)
    end

    test "every allowed field round-trips", %{state: state} do
      node = Node.new(%{type: :goal, label: "A"})
      {:ok, state} = ETS.add_node(state, node)
      created = ~U[2020-01-02 03:04:05Z]

      {:ok, state} =
        ETS.update_node(state, node.id, %{
          type: :decision,
          label: "B",
          status: :completed,
          confidence: 0.25,
          rationale: "why",
          metadata: %{k: "v"},
          created_at: created
        })

      {:ok, got} = ETS.get_node(state, node.id)

      assert {got.type, got.label, got.status, got.confidence, got.rationale, got.metadata,
              got.created_at} ==
               {:decision, "B", :completed, 0.25, "why", %{k: "v"}, created}
    end
  end

  describe "delete_node/2" do
    test "removes the edge from the surviving node's lookups in both directions", %{state: state} do
      n1 = graph_node("n1", :goal)
      n2 = graph_node("n2", :decision)
      {:ok, state} = ETS.add_node(state, n1)
      {:ok, state} = ETS.add_node(state, n2)
      {:ok, state} = ETS.add_edge(state, edge("n1", "n2"))
      {:ok, state} = ETS.add_edge(state, edge("n2", "n1"))

      {:ok, state} = ETS.delete_node(state, "n2")

      assert {:ok, []} = ETS.get_edges(state, "n1", :outgoing)
      assert {:ok, []} = ETS.get_edges(state, "n1", :incoming)
      assert {:ok, []} = ETS.get_edges(state, "n2", :outgoing)
      assert {:ok, []} = ETS.get_edges(state, "n2", :incoming)
    end

    test "cascades a self-loop edge without error", %{state: state} do
      {:ok, state} = ETS.add_node(state, graph_node("loop", :goal))
      {:ok, state} = ETS.add_edge(state, edge("loop", "loop"))

      {:ok, state} = ETS.delete_node(state, "loop")

      assert {:ok, []} = ETS.get_edges(state, "loop", :outgoing)
      assert {:ok, []} = ETS.get_edges(state, "loop", :incoming)
    end
  end

  describe "add_edge/2 and get_edges/3" do
    test "returns a node's edges in insertion order, ignoring unrelated edges", %{state: state} do
      {:ok, state} = ETS.add_node(state, graph_node("goal", :goal))

      # Interleave the goal's edges among the noise so a lookup that only
      # worked by scanning a prefix/suffix of the table would still be caught.
      {:ok, state} = add_unrelated_edges(state, 1..5_000)
      {:ok, state} = ETS.add_edge(state, edge("goal", "d1"))
      {:ok, state} = add_unrelated_edges(state, 5_001..10_000)
      {:ok, state} = ETS.add_edge(state, edge("goal", "d2"))
      {:ok, state} = ETS.add_edge(state, edge("goal", "d3"))

      # Measure only the work of this reader, not scheduler delays or GC of
      # the graph builder's heap. A full scan visits all 10,000 unrelated rows.
      reader =
        Task.async(fn ->
          {:reductions, before_lookup} = Process.info(self(), :reductions)
          result = ETS.get_edges(state, "goal", :outgoing)
          {:reductions, after_lookup} = Process.info(self(), :reductions)
          {result, after_lookup - before_lookup}
        end)

      assert {{:ok, outgoing}, reductions} = Task.await(reader)
      assert Enum.map(outgoing, & &1.to_id) == ["d1", "d2", "d3"]
      assert reductions < 10_000

      {:ok, incoming} = ETS.get_edges(state, "goal", :incoming)
      assert incoming == []
    end

    test "re-adding an edge id with new endpoints drops the old endpoints", %{state: state} do
      {:ok, state} =
        ETS.add_edge(state, Edge.new(%{id: "e", from_id: "a", to_id: "b", edge_type: :leads_to}))

      {:ok, state} =
        ETS.add_edge(state, Edge.new(%{id: "e", from_id: "c", to_id: "d", edge_type: :leads_to}))

      assert {:ok, []} = ETS.get_edges(state, "a", :outgoing)
      assert {:ok, []} = ETS.get_edges(state, "b", :incoming)
      assert {:ok, [%Edge{id: "e", to_id: "d"}]} = ETS.get_edges(state, "c", :outgoing)
      assert {:ok, [%Edge{id: "e", from_id: "c"}]} = ETS.get_edges(state, "d", :incoming)
    end
  end

  # ---------------------------------------------------------------------------
  # BFS queue discipline
  #
  # The frontier used to be a list grown with `q ++ [nid]`, which copies the
  # whole queue per enqueue and makes traversal O(V^2). These build a graph with
  # a deliberately wide frontier (the worst case for that append) and pin down
  # both the reachable set and the breadth-first ordering the queue guarantees.
  # ---------------------------------------------------------------------------

  describe "BFS traversal over a wide graph" do
    setup %{state: state} do
      {:ok, state} = ETS.add_node(state, graph_node("n-root", :goal))

      level1 = for i <- 1..1000, do: graph_node("n-l1-#{i}", :decision)
      level2 = for i <- 1..100, j <- 1..20, do: graph_node("n-l2-#{i}-#{j}", :action)

      for n <- level1 ++ level2, do: {:ok, _} = ETS.add_node(state, n)

      for n <- level1 do
        {:ok, _} = ETS.add_edge(state, edge("n-root", n.id))
      end

      for i <- 1..100, j <- 1..20 do
        {:ok, _} = ETS.add_edge(state, edge("n-l1-#{i}", "n-l2-#{i}-#{j}"))
      end

      %{
        state: state,
        level1_ids: MapSet.new(level1, & &1.id),
        level2_ids: MapSet.new(level2, & &1.id)
      }
    end

    test "descendants returns exactly the reachable set, once each", ctx do
      {:ok, desc} = ETS.query(ctx.state, :descendants, node_id: "n-root")
      ids = Enum.map(desc, & &1.id)

      assert length(ids) == 3000
      assert MapSet.new(ids) == MapSet.union(ctx.level1_ids, ctx.level2_ids)
    end

    test "descendants are emitted in breadth-first level order", ctx do
      {:ok, desc} = ETS.query(ctx.state, :descendants, node_id: "n-root")

      depths =
        Enum.map(desc, fn node ->
          if MapSet.member?(ctx.level1_ids, node.id), do: 1, else: 2
        end)

      # A FIFO frontier drains level 1 completely before touching level 2.
      # A LIFO frontier (or a mis-ordered queue) interleaves the two.
      assert depths == Enum.sort(depths)
      assert Enum.count(depths, &(&1 == 1)) == 1000
    end

    test "ancestors walks the same graph in reverse", ctx do
      {:ok, anc} = ETS.query(ctx.state, :ancestors, node_id: "n-l2-7-3")
      assert Enum.map(anc, & &1.id) == ["n-l1-7", "n-root"]
    end

    test "path_between crosses the wide frontier", ctx do
      {:ok, path} = ETS.query(ctx.state, :path_between, from_id: "n-root", to_id: "n-l2-42-11")
      assert Enum.map(path, & &1.id) == ["n-root", "n-l1-42", "n-l2-42-11"]
    end

    test "path_between returns [] for an unreachable target", ctx do
      {:ok, _} = ETS.add_node(ctx.state, graph_node("n-orphan", :observation))

      assert {:ok, []} =
               ETS.query(ctx.state, :path_between, from_id: "n-root", to_id: "n-orphan")
    end
  end

  defp graph_node(id, type), do: Node.new(%{id: id, type: type, label: id})

  defp edge(from_id, to_id),
    do: Edge.new(%{from_id: from_id, to_id: to_id, edge_type: :leads_to})

  defp add_unrelated_edges(state, range) do
    Enum.reduce(range, {:ok, state}, fn i, {:ok, state} ->
      ETS.add_edge(state, edge("noise_from_#{i}", "noise_to_#{i}"))
    end)
  end
end
