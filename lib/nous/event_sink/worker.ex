defmodule Nous.EventSink.Worker do
  @moduledoc false
  use GenServer

  alias Nous.EventSink.Envelope
  alias Nous.EventSinks
  alias Nous.Monitoring.Event

  @pending 1
  @dropped 2
  @publishing {__MODULE__, :publishing}

  def child_spec({name, opts}) do
    unless Keyword.keyword?(opts) and Enum.uniq_by(opts, &elem(&1, 0)) == opts do
      raise ArgumentError, "expected unique keyword options for event sink #{name}"
    end

    limit = Keyword.get(opts, :max_pending, 256)
    messages = Keyword.get(opts, :include_messages, false)
    adapter = opts[:adapter]

    unless is_integer(limit) and limit in 1..65_536 and is_boolean(messages) do
      raise ArgumentError, "expected :max_pending in 1..65536 and a boolean :include_messages"
    end

    unless is_atom(adapter) and Code.ensure_loaded?(adapter) and
             function_exported?(adapter, :init, 1) and function_exported?(adapter, :publish, 2) do
      raise ArgumentError, "expected a Nous.EventSink :adapter for #{name}"
    end

    options = Keyword.drop(opts, [:max_pending, :include_messages, :adapter])

    case adapter.init(options) do
      {:ok, state} ->
        publish = fn event -> adapter.publish(event, state) end
        %{id: name, start: {__MODULE__, :start_link, [name, limit, messages, publish]}}

      {:error, reason} when is_atom(reason) ->
        raise ArgumentError, "cannot configure event sink #{name}: #{reason}"
    end
  end

  # Runs in the supervisor on both first start and worker replacement.
  def start_link(name, limit, messages, publish) do
    queue = %{counts: :atomics.new(2, signed: false), limit: limit, messages: messages}

    with {:ok, pid} <- GenServer.start_link(__MODULE__, {name, queue, publish}) do
      :ets.insert(EventSinks, {name, Map.put(queue, :pid, pid)})
      {:ok, pid}
    end
  end

  @impl true
  def init({name, queue, publish}) do
    Process.flag(:trap_exit, true)
    Process.put(@publishing, true)
    id = {__MODULE__, name}
    :telemetry.detach(id)
    events = Nous.Eval.Telemetry.all_events()

    :ok =
      :telemetry.attach_many(id, events, &__MODULE__.handle_event/4, Map.put(queue, :pid, self()))

    {:ok, %{id: id, counts: queue.counts, publish: publish, sent: 0, failed: 0}}
  end

  @impl true
  def terminate(_, state), do: :telemetry.detach(state.id)

  def handle_event(name, measurements, metadata, queue) do
    if reserve(queue) do
      send(queue.pid, {:event, Envelope.telemetry(name, measurements, metadata)})
    end

    :ok
  end

  def session(queue, envelope, event) do
    if reserve(queue) do
      text = if queue.messages, do: message(event)

      # Keep opted-in plaintext out of worker status and last-message reports.
      if text do
        send(queue.pid, {:message, envelope, fn -> text end})
      else
        send(queue.pid, {:event, envelope})
      end
    end
  end

  defp message(%{type: type, data: %{content: text, metadata: metadata} = data})
       when type in [:user_message, :assistant_message] and is_map(metadata) do
    if data[:tool_calls] in [nil, []] and not Map.has_key?(metadata, :content_parts) and
         not Map.has_key?(metadata, "content_parts") and Event.text?(text) do
      Event.bounded(text)
    end
  end

  defp message(_), do: nil

  defp reserve(queue) do
    # Adapter calls must not feed their own telemetry back to the sinks.
    if Process.get(@publishing) || not Process.alive?(queue.pid) do
      false
    else
      admit(queue)
    end
  end

  defp admit(queue) do
    if :atomics.add_get(queue.counts, @pending, 1) <= queue.limit do
      true
    else
      :atomics.sub(queue.counts, @pending, 1)
      :atomics.add(queue.counts, @dropped, 1)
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
  def handle_info({:message, envelope, text}, state),
    do: deliver(Map.put(envelope, :message, text.()), state)

  def handle_info({:event, envelope}, state), do: deliver(envelope, state)

  defp deliver(event, state) do
    result = publish(state.publish, event)
    :atomics.sub(state.counts, @pending, 1)

    case result do
      :ok -> {:noreply, %{state | sent: state.sent + 1}}
      _ -> {:noreply, %{state | failed: state.failed + 1}}
    end
  end

  # Untrusted adapter failures can contain the entire request. Only expose
  # the failure count, not a return value, exception or stack trace.
  defp publish(callback, event) do
    callback.(event)
  catch
    _kind, _reason -> :error
  end
end
