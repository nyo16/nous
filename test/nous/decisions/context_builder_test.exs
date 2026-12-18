defmodule Nous.Decisions.ContextBuilderTest do
  use ExUnit.Case, async: true

  alias Nous.Decisions.ContextBuilder
  alias Nous.Decisions.Store.{Conformance, ETS}

  defmodule LegacyStore do
    defdelegate query(state, type, opts), to: ETS
    defdelegate get_edges(state, id, direction), to: ETS
    defdelegate get_node(state, id), to: ETS
  end

  test "ETS and stores without batch lookup preserve child order and edge-specific status" do
    {:ok, state} = ETS.init([])
    state = Conformance.context_graph(ETS, state)
    text = ContextBuilder.build(ETS, state)
    assert text == ContextBuilder.build(LegacyStore, state)
  end
end
