defmodule Nous.Eval.Trace.Collector.TableOwner do
  @moduledoc """
  Owns the trace tables independently of sample tasks, so a caller can
  finalize the partial trace of a killed sample.

  The tables are named and `:public`: telemetry handlers write synchronously
  from arbitrary emitting processes. Routing writes through the owner would
  serialize every event behind a GenServer call. Any code on this BEAM node
  can therefore read or modify in-flight traces; isolate untrusted code
  outside the node.
  """

  #   * registry - `set`, one row per collected trace:
  #     `{trace_id, owner, max_events, max_bytes, events, bytes, dropped}`.
  #     The last three are counters bumped with `:ets.update_counter/3`.
  #   * sink - `ordered_set` keyed `{trace_id, monotonic, unique}`, rows
  #     `{key, event_name, measurements, metadata, extra}`, so one trace's
  #     events are a contiguous key range in arrival order.
  #   * requests - `ordered_set` keyed `{trace_id, agent_run_id}`: a compact
  #     `{length, hash}` prefix fingerprint of the last model request of each
  #     run, for O(1)-ETS-copy request-message delta storage.
  #
  # A periodic sweep removes what a caller that died mid-sample left behind:
  # registrations whose owner is dead, and sink/request rows of traces that
  # are no longer registered (events that raced an unregister).

  use GenServer

  @registry :nous_eval_trace_registry
  @sink :nous_eval_trace_sink
  @requests :nous_eval_trace_requests

  @sweep_interval :timer.minutes(1)

  def registry, do: @registry
  def sink, do: @sink
  def requests, do: @requests

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  @spec ensure_started() :: :ok
  def ensure_started do
    if :ets.whereis(@registry) == :undefined do
      case Supervisor.start_child(Nous.Eval.Supervisor, __MODULE__) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        {:error, :already_present} -> restart()
      end
    else
      :ok
    end
  end

  defp restart do
    case Supervisor.restart_child(Nous.Eval.Supervisor, __MODULE__) do
      {:ok, _pid} -> :ok
      {:error, :running} -> :ok
    end
  end

  @doc false
  def attach(id, handler) do
    ensure_started()
    GenServer.call(__MODULE__, {:attach, id, handler})
  end

  @doc false
  def sweep do
    ensure_started()
    GenServer.call(__MODULE__, :sweep)
  end

  @impl true
  def init(_opts) do
    :ets.new(@sink, [:ordered_set, :public, :named_table, write_concurrency: true])
    :ets.new(@requests, [:ordered_set, :public, :named_table, write_concurrency: true])

    # Publish the registry last: concurrent callers use it as the readiness flag.
    :ets.new(@registry, [
      :set,
      :public,
      :named_table,
      read_concurrency: true,
      write_concurrency: true
    ])

    schedule_sweep()
    {:ok, nil}
  end

  # Serialize attachment with shutdown so an in-flight caller cannot
  # reinstall the global handler after the application has detached it.
  @impl true
  def handle_call({:attach, id, handler}, _from, state) do
    case :telemetry.attach_many(id, Nous.Eval.Telemetry.all_events(), handler, nil) do
      :ok -> {:reply, :ok, state}
      {:error, :already_exists} -> {:reply, :ok, state}
    end
  end

  def handle_call(:sweep, _from, state) do
    do_sweep()
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    do_sweep()
    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_interval)

  defp do_sweep do
    dead =
      :ets.select(@registry, [{{:"$1", :"$2", :_, :_, :_, :_, :_}, [], [{{:"$1", :"$2"}}]}])
      |> Enum.reject(fn {_trace_id, owner} -> is_pid(owner) and Process.alive?(owner) end)

    Enum.each(dead, fn {trace_id, _owner} -> :ets.delete(@registry, trace_id) end)

    sweep_sink(:ets.first(@sink))

    :ets.select(@requests, [{{{:"$1", :_}, :_}, [], [:"$1"]}])
    |> Enum.uniq()
    |> Enum.reject(&:ets.member(@registry, &1))
    |> Enum.each(&:ets.match_delete(@requests, {{&1, :_}, :_}))
  end

  # Walks the sink one trace at a time: `{trace_id, :end, :end}` sorts after
  # every `{trace_id, integer, integer}` key and before the next trace's keys,
  # so `:ets.next/2` jumps over a whole trace without visiting its rows.
  defp sweep_sink(:"$end_of_table"), do: :ok

  defp sweep_sink({trace_id, _monotonic, _unique}) do
    unless :ets.member(@registry, trace_id) do
      :ets.select_delete(@sink, [{{{trace_id, :_, :_}, :_, :_, :_, :_}, [], [true]}])
    end

    sweep_sink(:ets.next(@sink, {trace_id, :end, :end}))
  end
end
