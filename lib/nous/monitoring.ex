defmodule Nous.Monitoring do
  @moduledoc """
  Best-effort delivery of agent, model and tool observations to one Nous UI project.

  Disabled by default. Configure once at application startup, not per agent:

      config :nous, :monitoring,
        enabled: true,
        endpoint: System.fetch_env!("NOUS_UI_URL"),
        api_key: System.fetch_env!("NOUS_UI_API_KEY"),
        capture_content: false

  Use an HTTPS origin without a path (HTTP is allowed only on loopback) and a
  project key with `events:write`. Stop the standalone bridge before enabling
  this exporter. Changing credentials requires restarting the producer.

  Labels such as agent and tool names are metadata: use non-sensitive names.
  Session IDs are omitted unless `:session_key` is a separate secret of at least
  32 bytes, in which case only a keyed digest is sent. No prompts, answers,
  arguments, tool results or exception messages are sent by default.

  With `content:write`, use `capture_result/1` immediately after a selected run,
  or `capture_content: true` to capture every eligible turn. Delivery is ordered,
  never retried and bounded by `:max_pending` (default 256, including in-flight
  requests). New observations are dropped when full. A restart discards pending
  work and resets counters. Use `flush/1` before exiting a short-lived VM.
  """
  use GenServer

  alias Nous.Monitoring.{Event, Transport}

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
  def start_link([]), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @doc """
  Wait for previously queued deliveries and return cumulative counts. A timeout
  does not cancel deliveries. Returns an error if disabled or interrupted.
  """
  @spec flush(timeout()) ::
          %{sent: non_neg_integer(), failed: non_neg_integer(), dropped: non_neg_integer()}
          | {:error, :disabled | :timeout | :stopped}
  def flush(timeout \\ 5000) do
    GenServer.call(__MODULE__, :flush, timeout)
  catch
    :exit, {:noproc, _} -> {:error, :disabled}
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {_, {GenServer, :call, _}} -> {:error, :stopped}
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
  def init([]) do
    opts = Application.get_env(:nous, :monitoring, [])

    cond do
      opts[:enabled] != true -> :ignore
      Process.whereis(NousUiBridge) != nil -> {:stop, :standalone_bridge_running}
      true -> start_exporter(opts)
    end
  end

  defp start_exporter(opts) do
    limit = Keyword.get(opts, :max_pending, 256)
    automatic = Keyword.get(opts, :capture_content, false)

    unless is_integer(limit) and limit in 1..65_536 and is_boolean(automatic) do
      raise ArgumentError, "expected :max_pending in 1..65536 and boolean :capture_content"
    end

    transport = Transport.new!(opts)
    encoder = Event.session_encoder(opts[:session_key])
    Process.flag(:trap_exit, true)
    counts = :atomics.new(2, signed: false)
    queue = %{pid: self(), counts: counts, limit: limit, automatic: automatic}

    # An untrappable kill leaves a stale attachment. The registered worker
    # name makes replacement exclusive, including during supervisor restarts.
    :telemetry.detach(__MODULE__)

    :ok =
      :telemetry.attach_many(__MODULE__, @events, &__MODULE__.handle_event/4, {queue, encoder})

    :persistent_term.put(__MODULE__, queue)

    {:ok,
     %{
       transport: transport,
       counts: counts,
       sent: 0,
       failed: 0,
       receipts: %{},
       order: :queue.new()
     }}
  end

  @impl true
  def terminate(_, _) do
    :persistent_term.erase(__MODULE__)
    :telemetry.detach(__MODULE__)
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
      send(queue.pid, {:event, event})
    end

    :ok
  end

  def handle_event(_, _, _, _), do: :ok

  defp reserve(queue, count_drop \\ true) do
    if :atomics.add_get(queue.counts, @pending, 1) <= queue.limit and
         Process.whereis(NousUiBridge) == nil and Process.alive?(queue.pid) do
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

  defp process({:event, event}, state) do
    case Transport.deliver(state.transport, :post, Event.payload(event)) do
      :ok ->
        state = %{state | sent: state.sent + 1}
        if event.type == :run and event.phase == :stop, do: remember(state, event.id), else: state

      :error ->
        %{state | failed: state.failed + 1}
    end
  end

  defp process({:eligible, id}, state) do
    if state.receipts[id] == :delivered, do: put_in(state.receipts[id], :eligible), else: state
  end

  defp process({:capture, id, mode, turn}, state) do
    required = if mode == :automatic, do: :delivered, else: :eligible

    if state.receipts[id] == required do
      state = put_in(state.receipts[id], :consumed)

      case Transport.deliver(state.transport, :put, turn.()) do
        :ok -> %{state | sent: state.sent + 1}
        :error -> %{state | failed: state.failed + 1}
      end
    else
      state
    end
  end

  # Only keep successful terminal IDs, not results. Eviction fails closed:
  # delayed, duplicate and pre-restart captures cannot send another turn.
  defp remember(%{receipts: receipts} = state, id) when is_map_key(receipts, id), do: state

  defp remember(%{receipts: receipts, order: order} = state, id) do
    {receipts, order} =
      if map_size(receipts) == @recent_runs do
        {{:value, oldest}, rest} = :queue.out(order)
        {Map.delete(receipts, oldest), rest}
      else
        {receipts, order}
      end

    %{state | receipts: Map.put(receipts, id, :delivered), order: :queue.in(id, order)}
  end
end
