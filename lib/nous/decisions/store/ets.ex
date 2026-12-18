defmodule Nous.Decisions.Store.ETS do
  @moduledoc """
  ETS-backed decision graph store.

  Uses three unnamed ETS tables (nodes, edges, and an edge index keyed by
  endpoint) so multiple instances can coexist. Graph queries use in-memory BFS
  traversal.

  ## Ownership & lifetime

  Like `Nous.KnowledgeBase.Store.ETS`, this store is **intentionally
  run-scoped**: `init/1` hands the table references back in `state`, the caller
  threads them through `ctx` for the session, and the tables are reclaimed when
  the owning process exits. There is no supervised owner and no cross-run
  persistence — that is the design, not a leak. The tables are `:public` so the
  several processes that share a session's `state` (agent loop + tool tasks) can
  all write; access is gated by possession of the table reference, which stays
  inside `ctx`. Reach for a serializing owner process if you need cross-write
  atomicity or a lifetime longer than the session.

  ## Quick Start

      {:ok, state} = Nous.Decisions.Store.ETS.init([])
      node = Nous.Decisions.Node.new(%{type: :goal, label: "Ship v1.0"})
      {:ok, state} = Nous.Decisions.Store.ETS.add_node(state, node)

  """

  @behaviour Nous.Decisions.Store

  alias Nous.Decisions.{Node, Edge}

  @impl true
  @doc """
  Create the ETS tables for nodes, edges, and the edge endpoint index.

  ## Options

  None currently supported.
  """
  @spec init(keyword()) :: {:ok, map()}
  def init(_opts) do
    # read_concurrency only: all tables are read far more than written — every
    # traversal rebuilds the adjacency index from `edges` and does a `nodes`
    # lookup per visited neighbour, while writes are one-off graph construction.
    # write_concurrency is deliberately omitted: it costs a per-scheduler lock
    # stripe of memory and slows the single-writer inserts these stores do.
    nodes = :ets.new(:decision_nodes, [:set, :public, read_concurrency: true])
    edges = :ets.new(:decision_edges, [:set, :public, read_concurrency: true])

    # Secondary index `{{node_id, direction}, edge_id}` so `get_edges/3` is a
    # keyed lookup instead of a scan of the whole edge table.
    edge_index = :ets.new(:decision_edge_index, [:bag, :public, read_concurrency: true])

    {:ok, %{nodes: nodes, edges: edges, edge_index: edge_index}}
  end

  @impl true
  @spec add_node(map(), Node.t()) :: {:ok, map()}
  def add_node(%{nodes: nodes} = state, %Node{} = node) do
    :ets.insert(nodes, {node.id, node})
    {:ok, state}
  end

  @impl true
  @spec update_node(map(), String.t(), map()) :: {:ok, map()} | {:error, :not_found}
  def update_node(%{nodes: nodes} = state, id, updates) when is_map(updates) do
    Node.validate_updates!(updates)

    case get_node(state, id) do
      {:ok, node} ->
        now = DateTime.utc_now()
        updated = struct(node, Map.put(updates, :updated_at, now))
        :ets.insert(nodes, {id, updated})
        {:ok, state}

      error ->
        error
    end
  end

  @impl true
  @spec get_node(map(), String.t()) :: {:ok, Node.t()} | {:error, :not_found}
  def get_node(%{nodes: nodes}, id) do
    case :ets.lookup(nodes, id) do
      [{^id, node}] -> {:ok, node}
      [] -> {:error, :not_found}
    end
  end

  @impl true
  @spec delete_node(map(), String.t()) :: {:ok, map()}
  def delete_node(%{nodes: nodes} = state, id) do
    :ets.delete(nodes, id)

    # Cascade to every edge touching this node, found through the index rather
    # than by scanning the edge table.
    for direction <- [:outgoing, :incoming], edge_id <- index_lookup(state, id, direction) do
      remove_edge(state, edge_id)
    end

    {:ok, state}
  end

  @impl true
  @spec add_edge(map(), Edge.t()) :: {:ok, map()}
  def add_edge(%{edges: edges, edge_index: index} = state, %Edge{} = edge) do
    # `edges` is a :set, so re-adding an id replaces the row. Drop the old
    # row's index entries first or its former endpoints keep answering lookups.
    remove_edge(state, edge.id)

    :ets.insert(edges, {edge.id, edge})

    :ets.insert(index, [
      {{edge.from_id, :outgoing}, edge.id},
      {{edge.to_id, :incoming}, edge.id}
    ])

    {:ok, state}
  end

  @impl true
  @spec get_edges(map(), String.t(), :outgoing | :incoming) :: {:ok, [Edge.t()]}
  def get_edges(%{edges: edges} = state, node_id, direction)
      when direction in [:outgoing, :incoming] do
    results =
      for edge_id <- index_lookup(state, node_id, direction),
          [{^edge_id, edge}] <- [:ets.lookup(edges, edge_id)],
          do: edge

    {:ok, results}
  end

  @impl true
  def children(%{edges: edges, nodes: nodes} = state, ids) do
    grouped =
      Map.new(ids, fn id ->
        children =
          for edge_id <- index_lookup(state, id, :outgoing),
              [{_, edge}] <- [:ets.lookup(edges, edge_id)],
              [{_, node}] <- [:ets.lookup(nodes, edge.to_id)],
              do: {edge.edge_type, node}

        {id, children}
      end)

    {:ok, grouped}
  end

  @impl true
  @spec query(map(), atom(), keyword()) :: {:ok, [Node.t()]}
  def query(state, :active_goals, _opts) do
    # Push the type/status predicate into ETS (partial-map match) instead of
    # tab2list-copying every node and filtering in Elixir.
    results = select_nodes(state.nodes, %{type: :goal, status: :active})

    {:ok, results}
  end

  def query(state, :recent_decisions, opts) do
    limit = Keyword.get(opts, :limit, 10)

    results =
      state.nodes
      |> select_nodes(%{type: :decision})
      |> Enum.sort_by(& &1.created_at, {:desc, DateTime})
      |> Enum.take(limit)

    {:ok, results}
  end

  def query(state, :path_between, opts) do
    from_id = Keyword.fetch!(opts, :from_id)
    to_id = Keyword.fetch!(opts, :to_id)
    {:ok, bfs_path(state, from_id, to_id)}
  end

  def query(state, :descendants, opts) do
    node_id = Keyword.fetch!(opts, :node_id)
    {:ok, bfs_reachable(state, node_id, :outgoing)}
  end

  def query(state, :ancestors, opts) do
    node_id = Keyword.fetch!(opts, :node_id)
    {:ok, bfs_reachable(state, node_id, :incoming)}
  end

  def query(_state, _query_type, _opts) do
    {:ok, []}
  end

  # -- Private helpers --

  # Push a field-equality predicate into ETS via a partial-map matchspec, so we
  # only copy matching node rows instead of tab2list-copying every node first.
  defp select_nodes(table, field_match) when is_map(field_match) do
    table
    |> :ets.select([{{:_, field_match}, [], [:"$_"]}])
    |> Enum.map(fn {_id, node} -> node end)
  end

  defp all_edges(table) do
    :ets.tab2list(table) |> Enum.map(fn {_id, edge} -> edge end)
  end

  # Edge ids indexed under `{node_id, direction}`, in insertion order (a :bag
  # preserves it per key).
  defp index_lookup(%{edge_index: index}, node_id, direction) do
    for {_key, edge_id} <- :ets.lookup(index, {node_id, direction}), do: edge_id
  end

  # Delete an edge row and both of its index entries. A no-op for unknown ids,
  # which also makes it safe to hit the same edge twice while cascading a
  # self-loop from delete_node/2.
  defp remove_edge(%{edges: edges, edge_index: index}, edge_id) do
    case :ets.lookup(edges, edge_id) do
      [{^edge_id, edge}] ->
        :ets.delete(edges, edge_id)
        :ets.delete_object(index, {{edge.from_id, :outgoing}, edge_id})
        :ets.delete_object(index, {{edge.to_id, :incoming}, edge_id})

      [] ->
        :ok
    end
  end

  # BFS to find a path between two nodes, returning nodes along the path.
  # Build the edge adjacency index ONCE per traversal (was: a full edge-table
  # scan per visited node, giving O(V*E)).
  #
  # The frontier is an Erlang `:queue` (amortized O(1) in/out), not a list with
  # `rest ++ new`: tail-appending copied the whole frontier per enqueue, which
  # made the traversal O(V^2) and threw away the adjacency index's O(V+E) win.
  defp bfs_path(state, from_id, to_id) do
    case get_node(state, from_id) do
      {:ok, start_node} ->
        adj = build_adjacency(state)
        queue = :queue.in([start_node], :queue.new())
        do_bfs_path(state, adj, queue, to_id, MapSet.new([from_id]))

      {:error, :not_found} ->
        []
    end
  end

  defp do_bfs_path(state, adj, queue, to_id, visited) do
    case :queue.out(queue) do
      {:empty, _queue} ->
        []

      {{:value, current_path}, rest} ->
        visit_path(state, adj, current_path, rest, to_id, visited)
    end
  end

  defp visit_path(state, adj, current_path, rest, to_id, visited) do
    current_node = hd(current_path)

    if current_node.id == to_id do
      Enum.reverse(current_path)
    else
      edges = edges_for(adj, current_node.id, :outgoing)

      {new_queue, new_visited} =
        Enum.reduce(edges, {rest, visited}, fn edge, {q, vis} ->
          if MapSet.member?(vis, edge.to_id) do
            {q, vis}
          else
            case get_node(state, edge.to_id) do
              {:ok, next_node} ->
                {:queue.in([next_node | current_path], q), MapSet.put(vis, edge.to_id)}

              {:error, :not_found} ->
                {q, vis}
            end
          end
        end)

      do_bfs_path(state, adj, new_queue, to_id, new_visited)
    end
  end

  # BFS to find all reachable nodes in a given direction. Same `:queue`
  # frontier as bfs_path/3, for the same reason.
  defp bfs_reachable(state, start_id, direction) do
    adj = build_adjacency(state)
    queue = :queue.in(start_id, :queue.new())
    do_bfs_reachable(state, adj, queue, direction, MapSet.new([start_id]), [])
  end

  defp do_bfs_reachable(state, adj, queue, direction, visited, acc) do
    case :queue.out(queue) do
      {:empty, _queue} ->
        Enum.reverse(acc)

      {{:value, current_id}, rest} ->
        edges = edges_for(adj, current_id, direction)

        neighbor_ids =
          Enum.map(edges, fn edge ->
            case direction do
              :outgoing -> edge.to_id
              :incoming -> edge.from_id
            end
          end)

        {new_queue, new_visited, new_acc} =
          Enum.reduce(neighbor_ids, {rest, visited, acc}, fn nid, {q, vis, a} ->
            if MapSet.member?(vis, nid) do
              {q, vis, a}
            else
              case get_node(state, nid) do
                {:ok, node} ->
                  {:queue.in(nid, q), MapSet.put(vis, nid), [node | a]}

                {:error, :not_found} ->
                  {q, vis, a}
              end
            end
          end)

        do_bfs_reachable(state, adj, new_queue, direction, new_visited, new_acc)
    end
  end

  # Index every edge once into outgoing (by from_id) and incoming (by to_id)
  # adjacency maps so a traversal is O(V+E) instead of O(V*E).
  defp build_adjacency(%{edges: edges}) do
    all = all_edges(edges)

    %{
      outgoing: Enum.group_by(all, & &1.from_id),
      incoming: Enum.group_by(all, & &1.to_id)
    }
  end

  defp edges_for(adjacency, node_id, direction) do
    adjacency |> Map.fetch!(direction) |> Map.get(node_id, [])
  end
end
