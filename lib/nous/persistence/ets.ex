defmodule Nous.Persistence.ETS do
  @moduledoc """
  ETS-based persistence backend.

  Stores serialized context data in a named ETS table. The table is owned
  by a dedicated GenServer started on first use under the Nous application
  supervisor, so the table outlives transient callers.

  Reads AND writes go straight to ETS from the calling process; the owner
  exists to keep the table alive, sweep expired sessions, and enforce the
  size cap. Routing every `save/2` through the owner as a `GenServer.call`
  used to copy a serialized context three times (caller → owner mailbox →
  ETS) and serialise all writers behind one process.

  Data does not survive node restarts. Useful for development, testing,
  and short-lived sessions.

  ## Usage

      # In AgentServer config
      AgentServer.start_link(
        session_id: "session_123",
        agent_config: %{model: "openai:gpt-4", instructions: "Be helpful"},
        persistence: Nous.Persistence.ETS
      )

  """

  @behaviour Nous.Persistence

  @table :nous_persistence

  defmodule TableOwner do
    @moduledoc false
    use GenServer

    @table :nous_persistence

    # Unbounded growth (P-2): this table is owned by a supervised GenServer that
    # lives for the node's lifetime and retains every session's full serialized
    # message history. Bound it on both axes, because either alone leaves a
    # hole: a TTL does not stop a burst of short-lived sessions inside the
    # window, and a size cap alone lets one idle session pin memory forever.
    #
    # Defaults are deliberately loose so no existing user notices an eviction:
    # 24h is far longer than the dev/test sessions this backend is scoped to,
    # and 10_000 retained sessions is orders of magnitude past normal use.
    # Override (either bound may be :infinity to disable it):
    #
    #     config :nous, :persistence_ets,
    #       ttl: :timer.hours(1),
    #       max_entries: 500,
    #       sweep_interval: :timer.minutes(1)
    @default_ttl :timer.hours(24)
    @default_max_entries 10_000
    @default_sweep_interval :timer.minutes(5)

    # Both stores use {id, value, write_time} rows. The supervisor serializes
    # concurrent starts, including restarts of a stopped but retained spec.
    def ensure_started(table, child) do
      if :ets.whereis(table) == :undefined do
        case Supervisor.start_child(Nous.Supervisor, child) do
          {:ok, _pid} -> :ok
          {:error, {:already_started, _pid}} -> :ok
          {:error, :already_present} -> restart_child(child)
          {:error, reason} -> raise "cannot start #{inspect(child)}: #{inspect(reason)}"
        end
      else
        :ok
      end
    end

    defp restart_child(child) do
      case Supervisor.restart_child(Nous.Supervisor, child) do
        {:ok, _pid} -> :ok
        {:error, :running} -> :ok
        {:error, reason} -> raise "cannot restart #{inspect(child)}: #{inspect(reason)}"
      end
    end

    def start_link(_opts), do: start_link(__MODULE__, @table, :persistence_ets)

    def start_link(name, table, config) do
      GenServer.start_link(__MODULE__, {table, config}, name: name)
    end

    @impl true
    def init({table, config}) do
      :ets.new(table, [
        :named_table,
        :set,
        :public,
        read_concurrency: true,
        write_concurrency: true
      ])

      opts = Application.get_env(:nous, config, [])

      state = %{
        table: table,
        ttl: Keyword.get(opts, :ttl, @default_ttl),
        max_entries: Keyword.get(opts, :max_entries, @default_max_entries),
        sweep_interval: Keyword.get(opts, :sweep_interval, @default_sweep_interval)
      }

      schedule_sweep(state)

      {:ok, state}
    end

    # The cap check is an O(1) :ets.info(size) unless the table is over the
    # cap, so a cast per save is cheap; it keeps the trim off the caller's
    # critical path and serialises the (rare) O(n) eviction in one process.
    @impl true
    def handle_cast(:enforce_max_entries, state) do
      enforce_max_entries(state)
      {:noreply, state}
    end

    # `sync/0` exists so callers that need "every cast before this point has
    # been processed" (tests asserting on the cap) can wait for it.
    @impl true
    def handle_call(:sync, _from, state), do: {:reply, :ok, state}

    @impl true
    def handle_info(:sweep, state) do
      expire(state)
      schedule_sweep(state)
      {:noreply, state}
    end

    # Defining any handle_info/2 clause overrides the one `use GenServer`
    # injects, so the catch-all has to be explicit or a stray message crashes
    # the owner and takes the whole table with it.
    def handle_info(_msg, state), do: {:noreply, state}

    defp schedule_sweep(%{ttl: :infinity}), do: :ok

    defp schedule_sweep(%{sweep_interval: interval}) do
      Process.send_after(self(), :sweep, interval)
      :ok
    end

    # `saved_at` is write time, not access time: reads never update the table.
    defp expire(%{ttl: :infinity}), do: 0

    defp expire(%{table: table, ttl: ttl}) do
      cutoff = System.monotonic_time() - System.convert_time_unit(ttl, :millisecond, :native)
      :ets.select_delete(table, [{{:_, :_, :"$1"}, [{:"=<", :"$1", cutoff}], [true]}])
    end

    defp enforce_max_entries(%{max_entries: :infinity}), do: :ok

    defp enforce_max_entries(%{table: table, max_entries: max}) do
      case :ets.info(table, :size) - max do
        over when over > 0 ->
          # Trim in one batch down to ~90% of the cap instead of one row per
          # over-cap save: finding the oldest rows in a :set is an O(n) scan, so
          # a block eviction amortizes it over ~max/10 saves rather than paying
          # it on every single save once the table is full.
          drop = over + div(max, 10)

          table
          |> :ets.select([{{:"$1", :_, :"$2"}, [], [{{:"$2", :"$1"}}]}])
          |> Enum.sort()
          |> Enum.take(drop)
          |> Enum.each(fn {saved_at, key} ->
            # A concurrent save may have refreshed this key since the scan.
            :ets.match_delete(table, {key, :_, saved_at})
          end)

        _ ->
          :ok
      end
    end
  end

  @doc false
  def child_spec(_opts) do
    %{id: __MODULE__, start: {TableOwner, :start_link, [[]]}, type: :worker}
  end

  @doc false
  @spec ensure_started() :: :ok
  def ensure_started, do: TableOwner.ensure_started(@table, __MODULE__)

  @impl true
  def save(session_id, data) when is_binary(session_id) and is_map(data) do
    ensure_started()
    true = :ets.insert(@table, {session_id, data, System.monotonic_time()})
    GenServer.cast(TableOwner, :enforce_max_entries)
    :ok
  end

  @impl true
  def load(session_id) when is_binary(session_id) do
    ensure_started()

    case :ets.lookup(@table, session_id) do
      [{^session_id, data, _saved_at}] -> {:ok, data}
      [] -> {:error, :not_found}
    end
  end

  @impl true
  def delete(session_id) when is_binary(session_id) do
    ensure_started()
    :ets.delete(@table, session_id)
    :ok
  end

  @impl true
  def list do
    ensure_started()
    {:ok, :ets.select(@table, [{{:"$1", :_, :_}, [], [:"$1"]}])}
  end

  @doc """
  Remove all persisted sessions. Useful for tests.
  """
  @spec clear() :: :ok
  def clear do
    ensure_started()
    :ets.delete_all_objects(@table)
    :ok
  end

  @doc """
  Block until the owner has processed every size-cap check queued before
  this call. Only needed by callers that want to observe the cap
  synchronously (tests); `save/2` itself never waits for it.
  """
  @spec sync() :: :ok
  def sync do
    ensure_started()
    GenServer.call(TableOwner, :sync)
  end
end
