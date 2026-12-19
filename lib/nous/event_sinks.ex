defmodule Nous.EventSinks do
  @moduledoc """
  Fan out core and Eval telemetry and live session appends to `Nous.EventSink` adapters.

  Add sinks to `:nous, :event_sinks` and restart the producer. A named sink
  has its own admission limit, privacy setting and delivery counters. Removing
  the configuration and restarting disables all sinks.
  """
  use Supervisor

  alias Nous.EventSink.{Envelope, Worker}
  alias Nous.Session.Log
  alias Nous.Telemetry.RunScope

  @doc false
  def start_link([]) do
    case Application.get_env(:nous, :event_sinks, []) do
      [] -> :ignore
      sinks -> Supervisor.start_link(__MODULE__, children!(sinks), name: __MODULE__)
    end
  end

  defp children!(sinks) do
    unless Keyword.keyword?(sinks) and Enum.uniq_by(sinks, &elem(&1, 0)) == sinks do
      raise ArgumentError, "expected a keyword list of uniquely named event sinks"
    end

    Enum.map(sinks, fn {name, opts} -> Worker.child_spec({name, opts}) end)
  end

  @impl true
  def init(children) do
    # Only the supervisor can register a destination or opt it into messages.
    # Its table disappears on shutdown, including an untrappable kill.
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc """
  Wait for previously queued events. Returns cumulative `:sent`, `:failed`
  and `:dropped` counts keyed by sink name. The timeout covers all sinks;
  timing out does not cancel delivery. A worker restart resets its counters.
  """
  @spec flush(timeout()) ::
          %{
            optional(atom()) => %{
              sent: non_neg_integer(),
              failed: non_neg_integer(),
              dropped: non_neg_integer()
            }
          }
          | {:error, :disabled | :stopped | :timeout}
  def flush(timeout \\ 5000) do
    case queues() do
      [] -> {:error, :disabled}
      queues -> flush_queues(queues, timeout)
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {_, {GenServer, :call, _}} -> {:error, :stopped}
  end

  defp flush_queues(queues, timeout) do
    deadline = if timeout != :infinity, do: System.monotonic_time(:millisecond) + timeout

    Map.new(queues, fn {name, queue} ->
      remaining =
        if deadline, do: max(0, deadline - System.monotonic_time(:millisecond)), else: :infinity

      {name, GenServer.call(queue.pid, :flush, remaining)}
    end)
  end

  # Never put message text into a VM-wide :telemetry event. Build the
  # optional field only after admission, inside the selected sink's route.
  @doc false
  def appended(log, from) do
    if Log.count(log) > from and :ets.whereis(__MODULE__) != :undefined do
      dispatch(Log.since(log, from), queues())
    end

    :ok
  end

  defp queues do
    :ets.tab2list(__MODULE__)
  rescue
    # The tree may stop between the presence check and reading the table.
    ArgumentError -> []
  end

  defp dispatch(events, queues) do
    metadata = Envelope.correlation(RunScope.current())

    Enum.each(events, fn event ->
      envelope = %{
        name: "nous.session.#{event.type}",
        version: 1,
        timestamp_us: System.system_time(:microsecond),
        measurements: %{seq: event.seq},
        metadata: metadata
      }

      Enum.each(queues, fn {_name, queue} -> Worker.session(queue, envelope, event) end)
    end)
  end
end
