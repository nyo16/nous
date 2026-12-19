defmodule Nous.Monitoring do
  @moduledoc """
  Best-effort delivery of agent, model and tool observations to Nous UI,
  Langfuse and OTLP/HTTP collectors.

  Disabled by default. Configure once at application startup, not per agent:

      config :nous, :monitoring,
        enabled: true,
        endpoint: System.fetch_env!("NOUS_UI_URL"),
        api_key: System.fetch_env!("NOUS_UI_API_KEY"),
        capture_content: false

  The default `:nous_ui` backend uses a project key with `events:write`.
  Stop the standalone bridge before enabling it. For Langfuse instead:

      config :nous, :monitoring,
        enabled: true,
        backend: :langfuse,
        endpoint: "https://cloud.langfuse.com",
        project_id: System.fetch_env!("LANGFUSE_PROJECT_ID"),
        secret_key: System.fetch_env!("LANGFUSE_SECRET_KEY")

  Use an HTTPS origin for Nous UI and Langfuse. For `backend: :otlp`, set
  `:endpoint` to an OTLP/HTTP JSON traces URL (default path `/v1/traces`)
  and optionally supply `:headers` as a list of string pairs. HTTP is allowed
  only on loopback. Restart the producer after changing configuration.

  To send to multiple backends, replace the single destination options with
  `destinations: [nous_ui: [...], langfuse: [...], otlp: [...]]`. Set options
  separately for each backend. See the [observability guide](observability.html)
  for examples. Only Nous UI receives live starts or supports plaintext capture.

  Labels such as agent and tool names are metadata: use non-sensitive names.
  Session IDs are omitted unless `:session_key` is a separate secret of at least
  32 bytes, in which case only a keyed digest is sent. No prompts, answers,
  arguments, tool results or exception messages are sent by default.

  With `content:write` on Nous UI, use `capture_result/1` after a selected run,
  or `capture_content: true` to capture every eligible turn. Delivery is ordered,
  never retried and bounded per backend by `:max_pending` (default 256, including in-flight
  requests). New observations are dropped when full. A restart discards pending
  work and resets counters. Use `flush/1` before exiting a short-lived VM.
  """
  use GenServer

  alias Nous.Monitoring.{Config, Event, OTLP, Transport}

  @workers [nous_ui: __MODULE__, langfuse: __MODULE__.Langfuse, otlp: OTLP]

  @events [
    [:nous, :agent, :run, :start],
    [:nous, :agent, :run, :stop],
    [:nous, :agent, :run, :exception],
    [:nous, :agent, :model, :stop],
    [:nous, :agent, :model, :exception],
    [:nous, :agent, :tool_call, :stop]
  ]
  @pending 1
  @dropped 2
  @recent_runs 1024

  @doc false
  def start_link([]) do
    opts = Application.get_env(:nous, :monitoring, [])

    if opts[:enabled] == true do
      destinations = Config.destinations!(opts)

      if Process.whereis(NousUiBridge) && Enum.any?(destinations, &(&1.backend == :nous_ui)) do
        {:error, :standalone_bridge_running}
      else
        start_workers(destinations)
      end
    else
      :ignore
    end
  end

  defp start_workers([config]) do
    GenServer.start_link(__MODULE__, config, name: @workers[config.backend])
  end

  defp start_workers(destinations) do
    children =
      for config <- destinations do
        name = @workers[config.backend]
        %{id: config.backend, start: {GenServer, :start_link, [__MODULE__, config, [name: name]]}}
      end

    Supervisor.start_link(children, strategy: :one_for_one)
  end

  @typep counts :: %{
           sent: non_neg_integer(),
           failed: non_neg_integer(),
           dropped: non_neg_integer()
         }
  @typep report :: %{
           optional(:destinations) => %{atom() => counts()},
           sent: non_neg_integer(),
           failed: non_neg_integer(),
           dropped: non_neg_integer()
         }

  @doc """
  Wait for previously queued deliveries and return cumulative counts. With
  multiple destinations, totals include a `:destinations` map of per-backend
  counts. The timeout covers all workers and does not cancel deliveries.
  Returns an error if disabled or interrupted.
  """
  @spec flush(timeout()) :: report() | {:error, :disabled | :timeout | :stopped}
  def flush(timeout \\ 5000) do
    deadline = if timeout != :infinity, do: System.monotonic_time(:millisecond) + timeout

    for {backend, name} <- @workers, pid = Process.whereis(name) do
      remaining =
        if deadline, do: max(0, deadline - System.monotonic_time(:millisecond)), else: :infinity

      {backend, GenServer.call(pid, :flush, remaining)}
    end
    |> totals()
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {_, {GenServer, :call, _}} -> {:error, :stopped}
  end

  defp totals([]), do: {:error, :disabled}
  defp totals([{_, counts}]), do: counts

  defp totals(results) do
    Enum.reduce(results, %{destinations: Map.new(results), sent: 0, failed: 0, dropped: 0}, fn
      {_, counts}, acc ->
        %{
          acc
          | sent: acc.sent + counts.sent,
            failed: acc.failed + counts.failed,
            dropped: acc.dropped + counts.dropped
        }
    end)
  end

  @doc """
  Opt one successful `Nous.run/3` result into capture, returning it unchanged.

  Only complete, top-level plaintext agent turns with a user input and final
  answer of 1–16,384 UTF-8 bytes each qualify. Lazy streams and structured
  outputs are excluded. Each of the last #{@recent_runs} successfully reported
  runs can be captured at most once, even if the key lacks content permission.
  """
  @spec capture_result(result) :: result when result: var
  def capture_result(result) do
    case :persistent_term.get(__MODULE__, nil) do
      %{automatic: false} = queue -> enqueue_turn(result, queue, :manual)
      _ -> :ok
    end

    result
  end

  # Called only after the eager runner has returned successfully from its
  # callbacks. An output constrained by a schema/choice can itself be a string;
  # a binary output alone is not proof of a plaintext run.
  @doc false
  def completed({:ok, _} = result, :string) do
    case :persistent_term.get(__MODULE__, nil) do
      nil -> :ok
      %{automatic: true} = queue -> enqueue_turn(result, queue, :automatic)
      queue -> enqueue_turn(result, queue, :eligible)
    end

    result
  end

  def completed(result, _output_type), do: result

  defp enqueue_turn(
         {:ok,
          %{
            context: %{
              run: %{role: :agent, parent_agent_run_id: nil, trace_id: tid, agent_run_id: rid}
            },
            new_messages_truncated?: false,
            new_messages: [%{role: :user, content: input} = user | rest],
            output: output
          }},
         queue,
         mode
       ) do
    with id when is_binary(id) <- Event.id(tid, rid),
         true <- Event.text?(input) and Event.text?(output),
         true <- plain_turn?(user, rest),
         true <- reserve(queue, mode != :eligible) do
      # Never queue text for a metadata-only run. Keep opted-in turns opaque
      # to GenServer status and last-message inspection.
      if mode == :eligible do
        send(queue.pid, {:eligible, id})
      else
        input = Event.bounded(input)
        output = Event.bounded(output)
        turn = fn -> %{trace_id: id, input: input, output: output} end
        send(queue.pid, {:capture, id, mode, turn})
      end
    end
  end

  defp enqueue_turn(_, _, _), do: :ok

  # Message.user/1 also flattens images into a display string. Such a
  # rendering is not the user's plaintext and can include signed image URLs.
  defp plain_turn?(%{metadata: %{content_parts: _}}, _), do: false
  defp plain_turn?(%{metadata: %{"content_parts" => _}}, _), do: false
  defp plain_turn?(_, [%{role: :user} | _]), do: false

  defp plain_turn?(_, [_ | _] = messages) do
    case List.last(messages) do
      %{role: :assistant, content: text} = message when is_binary(text) ->
        metadata = Map.get(message, :metadata) || %{}

        is_map(metadata) and not Map.has_key?(metadata, :content_parts) and
          not Map.has_key?(metadata, "content_parts") and
          (Map.get(metadata, :finish_reason) || Map.get(metadata, "finish_reason")) not in [
            :length,
            :max_tokens,
            "length",
            "max_tokens",
            "MAX_TOKENS"
          ]

      _ ->
        false
    end
  end

  defp plain_turn?(_, _), do: false

  @impl true
  def init(config) do
    Process.flag(:trap_exit, true)
    counts = :atomics.new(2, signed: false)
    backend = config.backend
    name = @workers[backend]
    queue = %{pid: self(), counts: counts, limit: config.limit, backend: backend}

    # A killed worker can leave a stale attachment. Registration makes
    # replacement exclusive for this destination, even during a restart.
    :telemetry.detach(name)

    :ok =
      :telemetry.attach_many(name, @events, &__MODULE__.handle_event/4, {queue, config.encoder})

    if backend == :nous_ui do
      :persistent_term.put(__MODULE__, Map.put(queue, :automatic, config.automatic))
    end

    {:ok,
     %{
       backend: backend,
       transport: config.transport,
       counts: counts,
       sent: 0,
       failed: 0,
       recent: %{},
       order: :queue.new()
     }}
  end

  @impl true
  def terminate(_, state) do
    if state.backend == :nous_ui, do: :persistent_term.erase(__MODULE__)
    :telemetry.detach(@workers[state.backend])
  end

  @doc false
  def handle_event(
        [:nous, :agent, type, phase],
        measurements,
        %{trace_id: tid, agent_run_id: rid} = meta,
        {queue, encoder}
      ) do
    with id when is_binary(id) <- Event.id(tid, rid), true <- reserve(queue) do
      event = Event.new(type, phase, id, measurements, meta, encoder)

      if queue.backend == :nous_ui do
        send(queue.pid, {:event, event})
      else
        send(
          queue.pid,
          {:span, Map.merge(event, %{trace_id: Event.bounded(tid), run_id: Event.bounded(rid)})}
        )
      end
    end

    :ok
  end

  def handle_event(_, _, _, _), do: :ok

  defp reserve(queue, count_drop \\ true) do
    if :atomics.add_get(queue.counts, @pending, 1) <= queue.limit and
         (queue.backend != :nous_ui or Process.whereis(NousUiBridge) == nil) and
         Process.alive?(queue.pid) do
      true
    else
      :atomics.sub(queue.counts, @pending, 1)
      if count_drop, do: :atomics.add(queue.counts, @dropped, 1)
      false
    end
  end

  @impl true
  def handle_call(:flush, _, state) do
    counts = %{
      sent: state.sent,
      failed: state.failed,
      dropped: :atomics.get(state.counts, @dropped)
    }

    {:reply, counts, state}
  end

  @impl true
  def handle_info(message, state) do
    state = process(message, state)
    :atomics.sub(state.counts, @pending, 1)
    {:noreply, state}
  end

  # OTLP has no live-start request. Keep only sanitized run context for
  # subsequent spans. Abandoned streams must not grow this cache indefinitely.
  defp process({:span, %{phase: :start} = event}, state) do
    remember(state, {event.trace_id, event.run_id}, Map.take(event, [:agent, :parent, :session]))
  end

  defp process({:span, event}, state) do
    event =
      case state.recent[{event.trace_id, event.run_id}] do
        nil ->
          event

        start ->
          %{
            event
            | agent: event.agent || start.agent,
              parent: event.parent || start.parent,
              session: start.session
          }
      end

    payload = OTLP.payload(event, state.backend)

    case Transport.deliver(state.transport, :post, payload) do
      :ok -> %{state | sent: state.sent + 1}
      :error -> %{state | failed: state.failed + 1}
    end
  end

  defp process({:event, event}, state) do
    case Transport.deliver(state.transport, :post, Event.payload(event)) do
      :ok ->
        state = %{state | sent: state.sent + 1}

        if event.type == :run and event.phase == :stop,
          do: remember(state, event.id, :delivered),
          else: state

      :error ->
        %{state | failed: state.failed + 1}
    end
  end

  defp process({:eligible, id}, state) do
    if state.recent[id] == :delivered, do: put_in(state.recent[id], :eligible), else: state
  end

  defp process({:capture, id, mode, turn}, state) do
    required = if mode == :automatic, do: :delivered, else: :eligible

    if state.recent[id] == required do
      state = put_in(state.recent[id], :consumed)

      case Transport.deliver(state.transport, :put, turn.()) do
        :ok -> %{state | sent: state.sent + 1}
        :error -> %{state | failed: state.failed + 1}
      end
    else
      state
    end
  end

  # UI receipts never contain results. Eviction fails closed: delayed,
  # duplicate and pre-restart captures cannot send another turn.
  defp remember(%{recent: recent} = state, id, _) when is_map_key(recent, id), do: state

  defp remember(%{recent: recent, order: order} = state, id, value) do
    {recent, order} =
      if map_size(recent) == @recent_runs do
        {{:value, oldest}, rest} = :queue.out(order)
        {Map.delete(recent, oldest), rest}
      else
        {recent, order}
      end

    %{state | recent: Map.put(recent, id, value), order: :queue.in(id, order)}
  end
end
