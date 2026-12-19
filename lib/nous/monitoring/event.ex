defmodule Nous.Monitoring.Event do
  @moduledoc false

  alias Nous.{Model, Usage}

  @counters [
    :input_tokens,
    :output_tokens,
    :total_tokens,
    :cache_creation_input_tokens,
    :cache_read_input_tokens,
    :iterations,
    :requests,
    :tool_calls
  ]
  @tool_failures [
    :hook_denied,
    :hook_stage_failed,
    :collapsed,
    :approval_rejected,
    :invalid_arguments,
    :not_found,
    :timeout,
    :crashed
  ]

  def id(tid, rid)
      when is_binary(tid) and is_binary(rid) and byte_size(tid) + byte_size(rid) < 255 do
    if text?(tid) and text?(rid), do: tid <> ":" <> rid
  end

  def id(_, _), do: nil

  def text?(value) do
    is_binary(value) and byte_size(value) in 1..16_384 and String.valid?(value) and
      not String.contains?(value, <<0>>)
  end

  # A small sub-binary can otherwise keep an entire response buffer alive
  # until the queue drains.
  def bounded(text) do
    if :binary.referenced_byte_size(text) > 16_384, do: :binary.copy(text), else: text
  end

  def session_encoder(nil), do: nil

  def session_encoder(key) when is_binary(key) and byte_size(key) >= 32 do
    fn id ->
      :crypto.mac(:hmac, :sha256, key, ["nous-ui:session:v1:", id])
      |> Base.encode16(case: :lower)
    end
  end

  def session_encoder(_), do: raise(ArgumentError, ":session_key must be at least 32 bytes")

  # Runs on the agent. Never queue the telemetry map: it may contain turns,
  # raw tool calls, provider responses, exception reasons and stacktraces.
  def new(type, phase, id, measurements, meta, encoder) do
    time =
      case measurements[:system_time] do
        value when is_integer(value) -> value
        _ -> System.system_time()
      end

    duration =
      case measurements[:duration] do
        value when is_integer(value) and value >= 0 -> value
        _ -> 0
      end

    %{
      id: id,
      type: type,
      phase: phase,
      time: time,
      start: time - duration,
      failure: failure(phase, meta),
      usage: counters(measurements),
      provider: label(meta[:active_model_provider] || meta[:model_provider]),
      model: label(meta[:active_model_name] || meta[:model_name]),
      agent: label(meta[:agent_name]),
      tool: label(meta[:tool_name]),
      parent: label(meta[:parent_agent_run_id]),
      session: session(type, phase, meta[:session_id], encoder)
    }
  end

  defp counters(measurements) do
    for key <- @counters,
        value = Map.get(measurements, key),
        is_integer(value) and value in 0..0x7FFF_FFFF_FFFF_FFFF,
        into: %{},
        do: {key, value}
  end

  defp label(value) when is_atom(value), do: value

  defp label(value) when is_binary(value) and byte_size(value) <= 255 do
    if text?(value), do: bounded(value)
  end

  defp label(_), do: nil

  defp session(:run, :start, id, encoder) when is_function(encoder, 1) do
    if text?(id) and String.trim(id) != "", do: encoder.(id)
  end

  defp session(_, _, _, _), do: nil

  defp failure(:exception, %{kind: kind}) when kind in [:throw, :exit], do: kind
  defp failure(:exception, _), do: :error
  defp failure(_, %{outcome: :executed, error: nil}), do: nil
  defp failure(_, %{outcome: outcome}) when outcome in @tool_failures, do: outcome
  defp failure(_, %{outcome: _}), do: :tool_error
  defp failure(_, _), do: nil

  def payload(event) do
    terminal = event.phase != :start

    %{
      trace_id: event.id,
      start_time_unix_nano: System.convert_time_unit(event.start, :native, :nanosecond),
      end_time_unix_nano:
        if(terminal, do: System.convert_time_unit(event.time, :native, :nanosecond)),
      status: if(terminal, do: %{code: if(event.failure, do: "ERROR", else: "OK")}),
      error: if(event.failure, do: %{kind: event.failure})
    }
    |> Map.merge(span(event))
  end

  defp span(%{type: :tool_call, tool: tool}) do
    %{name: "gen_ai.tool", span_id: span_id(), attributes: %{"gen_ai.tool.name" => tool}}
  end

  defp span(%{type: :run, usage: usage} = event) do
    attrs =
      Map.merge(attributes(event), %{
        "gen_ai.agent.name" => event.agent || event.model,
        "nous.agent.requests" => usage[:requests],
        "nous.agent.iterations" => usage[:iterations],
        "nous.agent.tool_calls" => usage[:tool_calls]
      })

    run = %{
      name: "gen_ai.agent.invoke",
      metadata: %{parent_agent_run_id: event.parent},
      attributes: attrs
    }

    if event.session, do: Map.put(run, :session_id, event.session), else: run
  end

  defp span(%{type: :model} = event) do
    price = cost(event)
    usd = if price, do: :erlang.float_to_binary(price, decimals: 6)

    %{
      name: "gen_ai.chat",
      span_id: span_id(),
      attributes: Map.put(attributes(event), "nous.cost_usd", usd)
    }
  end

  defp attributes(event) do
    %{
      "gen_ai.provider.name" => event.provider,
      "gen_ai.request.model" => event.model,
      "gen_ai.usage.input_tokens" => event.usage[:input_tokens],
      "gen_ai.usage.output_tokens" => event.usage[:output_tokens],
      "gen_ai.usage.total_tokens" => event.usage[:total_tokens]
    }
  end

  def cost(%{provider: provider, model: model, usage: %{total_tokens: _} = usage})
      when is_atom(provider) and is_binary(model) do
    case Usage.cost(struct(Usage, usage), %Model{provider: provider, model: model}) do
      {:ok, price} -> price.total
      {:error, :unknown_model} -> nil
    end
  end

  def cost(_), do: nil

  def span_id, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
end
