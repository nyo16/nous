defmodule Nous.Decisions.ContextBuilderTest do
  use ExUnit.Case, async: true

  alias Nous.Decisions.{ContextBuilder, Edge, Node}
  alias Nous.Decisions.Store.ETS

  defmodule LegacyStore do
    defdelegate query(state, type, opts), to: ETS
    defdelegate get_edges(state, id, direction), to: ETS
    defdelegate get_node(state, id), to: ETS
  end

  test "ETS and stores without batch lookup preserve child order and edge-specific status" do
    state = graph(ETS)
    text = ContextBuilder.build(ETS, state)
    assert_context(text)
    assert text == ContextBuilder.build(LegacyStore, state)
  end

  if Code.ensure_loaded?(Duckdbex) do
    alias Nous.Decisions.Store.DuckDB

    @tag :duckdb
    test "joined DuckDB children remain with their goals and exclude dangling edges" do
      state = graph(DuckDB)
      assert_context(ContextBuilder.build(DuckDB, state))
      Duckdbex.release(state.conn)
      Duckdbex.release(state.db)
    end
  end

  defp graph(store) do
    {:ok, state} = store.init([])

    for {id, type} <- [{"a", :goal}, {"b", :goal}, {"x", :option}, {"y", :option}] do
      node = Node.new(%{id: id, label: String.upcase(id), type: type})
      {:ok, _} = store.add_node(state, node)
    end

    for {from, to, type} <- [
          {"a", "y", :chosen},
          {"b", "y", :rejected},
          {"a", "missing", :requires},
          {"a", "x", :requires}
        ] do
      edge = Edge.new(%{from_id: from, to_id: to, edge_type: type})
      {:ok, _} = store.add_edge(state, edge)
    end

    state
  end

  defp assert_context(text) do
    assert text =~ "- [a] A (status: active)\n  └─ [y] Y (chosen)\n  └─ [x] X (active)"
    assert text =~ "- [b] B (status: active)\n  └─ [y] Y (rejected)"
    refute text =~ "missing"
  end
end
