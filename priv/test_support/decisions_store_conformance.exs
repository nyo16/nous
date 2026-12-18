defmodule Nous.Decisions.Store.Conformance do
  @moduledoc """
  Shared node, edge, traversal and context tests for a `Nous.Decisions.Store`.

      use Nous.Decisions.Store.Conformance, store: MyApp.Store, init_opts: []

  Each test calls `init/1` for a fresh store. Pass `:tag` to tag all generated tests.
  """

  alias Nous.Decisions.{Edge, Node}

  @doc false
  def context_graph(store, state) do
    nodes = [{"a", :goal}, {"b", :goal}, {"x", :option}, {"y", :option}]

    state =
      for {id, type} <- nodes, reduce: state do
        state ->
          node = Node.new(%{id: id, label: String.upcase(id), type: type})
          {:ok, state} = store.add_node(state, node)
          state
      end

    for {from, to, type} <- [
          {"a", "y", :chosen},
          {"b", "y", :rejected},
          {"a", "missing", :requires},
          {"a", "x", :requires}
        ],
        reduce: state do
      state ->
        edge = Edge.new(%{from_id: from, to_id: to, edge_type: type})
        {:ok, state} = store.add_edge(state, edge)
        state
    end
  end

  defmacro __using__(opts) do
    store = Keyword.fetch!(opts, :store)
    init_opts = Keyword.get(opts, :init_opts, [])
    tag = Keyword.get(opts, :tag)

    quote bind_quoted: [store: store, init_opts: init_opts, tag: tag] do
      use ExUnit.Case, async: true

      alias Nous.Decisions.{Edge, Node}

      @store store
      @init_opts init_opts

      if tag, do: @moduletag(tag)

      setup do
        {:ok, state} = @store.init(@init_opts)
        %{state: state}
      end

      describe "add_node/2 and get_node/2" do
        test "roundtrip stores and fetches a node", %{state: state} do
          node = Node.new(%{type: :goal, label: "Ship v1.0", confidence: 0.8})
          {:ok, state} = @store.add_node(state, node)

          assert {:ok, fetched} = @store.get_node(state, node.id)
          assert fetched.id == node.id
          assert fetched.label == "Ship v1.0"
          assert fetched.type == :goal
          assert fetched.status == :active
          assert fetched.confidence == 0.8
        end

        test "get_node returns error for non-existent node", %{state: state} do
          assert {:error, :not_found} = @store.get_node(state, "nonexistent")
        end
      end

      describe "update_node/3" do
        test "updates specific fields", %{state: state} do
          node = Node.new(%{type: :goal, label: "Original", confidence: 0.5})
          {:ok, state} = @store.add_node(state, node)

          {:ok, state} = @store.update_node(state, node.id, %{confidence: 0.9, label: "Updated"})

          {:ok, updated} = @store.get_node(state, node.id)
          assert updated.confidence == 0.9
          assert updated.label == "Updated"
          assert DateTime.compare(updated.updated_at, node.updated_at) in [:gt, :eq]
        end

        test "returns error when node not found", %{state: state} do
          assert {:error, :not_found} =
                   @store.update_node(state, "nonexistent", %{confidence: 1.0})
        end
      end

      describe "delete_node/2" do
        test "removes a node and its edges", %{state: state} do
          n1 = Node.new(%{type: :goal, label: "Goal"})
          n2 = Node.new(%{type: :decision, label: "Decision"})
          {:ok, state} = @store.add_node(state, n1)
          {:ok, state} = @store.add_node(state, n2)

          edge = Edge.new(%{from_id: n1.id, to_id: n2.id, edge_type: :leads_to})
          {:ok, state} = @store.add_edge(state, edge)

          {:ok, state} = @store.delete_node(state, n1.id)

          assert {:error, :not_found} = @store.get_node(state, n1.id)
          # Edge should also be removed
          {:ok, edges} = @store.get_edges(state, n2.id, :incoming)
          assert edges == []
        end
      end

      describe "add_edge/2 and get_edges/3" do
        test "stores and retrieves outgoing edges", %{state: state} do
          n1 = Node.new(%{type: :goal, label: "Goal"})
          n2 = Node.new(%{type: :decision, label: "Decision"})
          {:ok, state} = @store.add_node(state, n1)
          {:ok, state} = @store.add_node(state, n2)

          edge = Edge.new(%{from_id: n1.id, to_id: n2.id, edge_type: :leads_to})
          {:ok, state} = @store.add_edge(state, edge)

          {:ok, outgoing} = @store.get_edges(state, n1.id, :outgoing)
          assert length(outgoing) == 1
          assert hd(outgoing).to_id == n2.id
          assert hd(outgoing).edge_type == :leads_to
        end

        test "stores and retrieves incoming edges", %{state: state} do
          n1 = Node.new(%{type: :goal, label: "Goal"})
          n2 = Node.new(%{type: :decision, label: "Decision"})
          {:ok, state} = @store.add_node(state, n1)
          {:ok, state} = @store.add_node(state, n2)

          edge = Edge.new(%{from_id: n1.id, to_id: n2.id, edge_type: :chosen})
          {:ok, state} = @store.add_edge(state, edge)

          {:ok, incoming} = @store.get_edges(state, n2.id, :incoming)
          assert length(incoming) == 1
          assert hd(incoming).from_id == n1.id
        end

        test "returns empty list when no edges", %{state: state} do
          n1 = Node.new(%{type: :goal, label: "Lonely"})
          {:ok, state} = @store.add_node(state, n1)

          {:ok, edges} = @store.get_edges(state, n1.id, :outgoing)
          assert edges == []
        end
      end

      describe "query/3 :active_goals" do
        test "returns only active goal nodes", %{state: state} do
          g1 = Node.new(%{type: :goal, label: "Active", status: :active})
          g2 = Node.new(%{type: :goal, label: "Done", status: :completed})
          d = Node.new(%{type: :decision, label: "Not a goal", status: :active})

          {:ok, state} = @store.add_node(state, g1)
          {:ok, state} = @store.add_node(state, g2)
          {:ok, state} = @store.add_node(state, d)

          {:ok, goals} = @store.query(state, :active_goals, [])
          assert length(goals) == 1
          assert hd(goals).label == "Active"
        end
      end

      describe "query/3 :recent_decisions" do
        test "returns decisions sorted by created_at desc with limit", %{state: state} do
          d1 = Node.new(%{type: :decision, label: "First", created_at: ~U[2024-01-01 00:00:00Z]})
          d2 = Node.new(%{type: :decision, label: "Second", created_at: ~U[2024-06-01 00:00:00Z]})
          d3 = Node.new(%{type: :decision, label: "Third", created_at: ~U[2024-12-01 00:00:00Z]})

          {:ok, state} = @store.add_node(state, d1)
          {:ok, state} = @store.add_node(state, d2)
          {:ok, state} = @store.add_node(state, d3)

          {:ok, decisions} = @store.query(state, :recent_decisions, limit: 2)
          assert length(decisions) == 2
          labels = Enum.map(decisions, & &1.label)
          assert labels == ["Third", "Second"]
        end
      end

      describe "query/3 :descendants" do
        test "returns all reachable nodes from a start node", %{state: state} do
          #  A -> B -> C
          #       └-> D
          a = Node.new(%{type: :goal, label: "A"})
          b = Node.new(%{type: :decision, label: "B"})
          c = Node.new(%{type: :action, label: "C"})
          d = Node.new(%{type: :outcome, label: "D"})

          {:ok, state} = @store.add_node(state, a)
          {:ok, state} = @store.add_node(state, b)
          {:ok, state} = @store.add_node(state, c)
          {:ok, state} = @store.add_node(state, d)

          {:ok, state} =
            @store.add_edge(state, Edge.new(%{from_id: a.id, to_id: b.id, edge_type: :leads_to}))

          {:ok, state} =
            @store.add_edge(state, Edge.new(%{from_id: b.id, to_id: c.id, edge_type: :leads_to}))

          {:ok, state} =
            @store.add_edge(state, Edge.new(%{from_id: b.id, to_id: d.id, edge_type: :leads_to}))

          {:ok, desc} = @store.query(state, :descendants, node_id: a.id)
          desc_labels = Enum.map(desc, & &1.label) |> Enum.sort()
          assert desc_labels == ["B", "C", "D"]
        end
      end

      describe "query/3 :ancestors" do
        test "returns all nodes that can reach the target", %{state: state} do
          # A -> B -> C
          a = Node.new(%{type: :goal, label: "A"})
          b = Node.new(%{type: :decision, label: "B"})
          c = Node.new(%{type: :outcome, label: "C"})

          {:ok, state} = @store.add_node(state, a)
          {:ok, state} = @store.add_node(state, b)
          {:ok, state} = @store.add_node(state, c)

          {:ok, state} =
            @store.add_edge(state, Edge.new(%{from_id: a.id, to_id: b.id, edge_type: :leads_to}))

          {:ok, state} =
            @store.add_edge(state, Edge.new(%{from_id: b.id, to_id: c.id, edge_type: :leads_to}))

          {:ok, anc} = @store.query(state, :ancestors, node_id: c.id)
          anc_labels = Enum.map(anc, & &1.label) |> Enum.sort()
          assert anc_labels == ["A", "B"]
        end
      end

      describe "query/3 :path_between" do
        test "finds a path between two nodes", %{state: state} do
          # A -> B -> C -> D
          a = Node.new(%{type: :goal, label: "A"})
          b = Node.new(%{type: :decision, label: "B"})
          c = Node.new(%{type: :action, label: "C"})
          d = Node.new(%{type: :outcome, label: "D"})

          {:ok, state} = @store.add_node(state, a)
          {:ok, state} = @store.add_node(state, b)
          {:ok, state} = @store.add_node(state, c)
          {:ok, state} = @store.add_node(state, d)

          {:ok, state} =
            @store.add_edge(state, Edge.new(%{from_id: a.id, to_id: b.id, edge_type: :leads_to}))

          {:ok, state} =
            @store.add_edge(state, Edge.new(%{from_id: b.id, to_id: c.id, edge_type: :leads_to}))

          {:ok, state} =
            @store.add_edge(state, Edge.new(%{from_id: c.id, to_id: d.id, edge_type: :leads_to}))

          {:ok, path} = @store.query(state, :path_between, from_id: a.id, to_id: d.id)
          path_labels = Enum.map(path, & &1.label)
          assert path_labels == ["A", "B", "C", "D"]
        end

        test "returns empty list when no path exists", %{state: state} do
          a = Node.new(%{type: :goal, label: "A"})
          b = Node.new(%{type: :goal, label: "B"})

          {:ok, state} = @store.add_node(state, a)
          {:ok, state} = @store.add_node(state, b)

          {:ok, path} = @store.query(state, :path_between, from_id: a.id, to_id: b.id)
          assert path == []
        end
      end

      describe "full workflow" do
        test "goal -> decision -> action -> outcome", %{state: state} do
          # Create goal
          goal = Node.new(%{type: :goal, label: "Implement authentication"})
          {:ok, state} = @store.add_node(state, goal)

          # Create decision
          decision =
            Node.new(%{
              type: :decision,
              label: "Use JWT tokens",
              rationale: "Simpler for API auth"
            })

          {:ok, state} = @store.add_node(state, decision)

          {:ok, state} =
            @store.add_edge(
              state,
              Edge.new(%{from_id: goal.id, to_id: decision.id, edge_type: :leads_to})
            )

          # Create action
          action = Node.new(%{type: :action, label: "Integrate Guardian library"})
          {:ok, state} = @store.add_node(state, action)

          {:ok, state} =
            @store.add_edge(
              state,
              Edge.new(%{from_id: decision.id, to_id: action.id, edge_type: :chosen})
            )

          # Record outcome
          outcome =
            Node.new(%{type: :outcome, label: "Auth working, all tests pass", status: :completed})

          {:ok, state} = @store.add_node(state, outcome)

          {:ok, state} =
            @store.add_edge(
              state,
              Edge.new(%{from_id: action.id, to_id: outcome.id, edge_type: :leads_to})
            )

          assert {:ok, [active]} = @store.query(state, :active_goals, [])
          assert active.id == goal.id

          # Verify the full path
          {:ok, path} = @store.query(state, :path_between, from_id: goal.id, to_id: outcome.id)
          assert length(path) == 4
          assert Enum.map(path, & &1.type) == [:goal, :decision, :action, :outcome]

          # Verify descendants of goal
          {:ok, desc} = @store.query(state, :descendants, node_id: goal.id)
          assert length(desc) == 3

          # Verify ancestors of outcome
          {:ok, anc} = @store.query(state, :ancestors, node_id: outcome.id)
          assert length(anc) == 3

          # Mark goal as completed
          {:ok, state} = @store.update_node(state, goal.id, %{status: :completed})
          {:ok, goals} = @store.query(state, :active_goals, [])
          assert goals == []
        end
      end

      if Code.ensure_loaded?(store) and function_exported?(store, :children, 2) do
        test "children stay with their goals in order and exclude dangling edges", %{state: state} do
          state = Nous.Decisions.Store.Conformance.context_graph(@store, state)
          text = Nous.Decisions.ContextBuilder.build(@store, state)

          assert text =~ "- [a] A (status: active)\n  └─ [y] Y (chosen)\n  └─ [x] X (active)"
          assert text =~ "- [b] B (status: active)\n  └─ [y] Y (rejected)"
          refute text =~ "missing"
        end
      end
    end
  end
end
