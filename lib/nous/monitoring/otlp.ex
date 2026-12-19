defmodule Nous.Monitoring.OTLP do
  @moduledoc false

  alias Nous.Monitoring.Event

  @resource %{attributes: [%{key: "service.name", value: %{stringValue: "nous"}}]}
  @scope %{name: "Nous.Monitoring"}
  @internal 1
  @client 3

  @spec payload(map(), :otlp | :langfuse) :: map()
  def payload(event, backend) do
    scope = %{scope: @scope, spans: [span(event, backend)]}
    %{resourceSpans: [%{resource: @resource, scopeSpans: [scope]}]}
  end

  defp span(event, backend) do
    {operation, label, kind, observation} = operation(event)
    {id, parent} = span_ids(event)

    span = %{
      traceId: hex_id(event.trace_id, 32),
      spanId: id,
      name: if(label in [nil, false, true], do: operation, else: "#{operation} #{label}"),
      kind: kind,
      startTimeUnixNano: timestamp(event.start),
      endTimeUnixNano: timestamp(event.time),
      status: %{code: if(event.failure, do: 2, else: 1)},
      attributes:
        event
        |> attributes()
        |> attr("gen_ai.operation.name", operation)
        |> attr("gen_ai.conversation.id", event.session)
        |> attr("error.type", event.failure)
        |> attr("langfuse.observation.type", if(backend == :langfuse, do: observation))
    }

    if parent && parent != id, do: Map.put(span, :parentSpanId, parent), else: span
  end

  defp operation(%{type: :run, agent: name}), do: {"invoke_agent", name, @internal, "agent"}
  defp operation(%{type: :model, model: name}), do: {"chat", name, @client, "generation"}
  defp operation(%{type: :tool_call, tool: name}), do: {"execute_tool", name, @internal, "tool"}

  defp span_ids(%{type: :run, run_id: run, parent: parent}) do
    {hex_id(run, 16), if(is_binary(parent), do: hex_id(parent, 16))}
  end

  defp span_ids(event), do: {Event.span_id(), hex_id(event.run_id, 16)}

  # Caller-supplied IDs need not be hex. The same run must resolve to the same
  # span whether it appears as a parent, the run itself or a child's owner.
  defp hex_id(id, size) do
    if byte_size(id) == size and id =~ ~r/\A(?!0+\z)[0-9a-fA-F]+\z/ do
      id
    else
      :crypto.hash(:sha256, id)
      |> binary_part(0, div(size, 2))
      |> Base.encode16(case: :lower)
    end
  end

  defp timestamp(time) do
    time
    |> System.convert_time_unit(:native, :nanosecond)
    |> max(0)
    |> min(0xFFFF_FFFF_FFFF_FFFF)
    |> Integer.to_string()
  end

  # Run counters describe orchestration; only generations report tokens and cost.
  defp attributes(%{type: :run, usage: usage} = event) do
    event
    |> model_attributes()
    |> attr("gen_ai.agent.name", event.agent)
    |> attr("nous.agent.requests", usage[:requests])
    |> attr("nous.agent.iterations", usage[:iterations])
    |> attr("nous.agent.tool_calls", usage[:tool_calls])
  end

  defp attributes(%{type: :model, usage: usage} = event) do
    # GenAI includes cache hits and writes in input. Anthropic reports them
    # separately; keep the original counters for provider-specific pricing.
    extra =
      if event.provider in [:anthropic, "anthropic"] do
        Map.get(usage, :cache_creation_input_tokens, 0) +
          Map.get(usage, :cache_read_input_tokens, 0)
      else
        0
      end

    event
    |> model_attributes()
    |> attr("gen_ai.usage.input_tokens", usage[:input_tokens] && usage.input_tokens + extra)
    |> attr("gen_ai.usage.output_tokens", usage[:output_tokens])
    |> attr("gen_ai.usage.total_tokens", usage[:total_tokens] && usage.total_tokens + extra)
    |> attr("gen_ai.usage.cache_creation.input_tokens", usage[:cache_creation_input_tokens])
    |> attr("gen_ai.usage.cache_read.input_tokens", usage[:cache_read_input_tokens])
    |> attr("gen_ai.usage.cost", Event.cost(event))
  end

  defp attributes(%{type: :tool_call, tool: tool}), do: attr([], "gen_ai.tool.name", tool)

  defp model_attributes(event) do
    []
    |> attr("gen_ai.provider.name", provider(event.provider))
    |> attr("gen_ai.request.model", event.model)
  end

  defp provider(value) when value in [:gemini, "gemini"], do: "gcp.gemini"
  defp provider(value) when value in [:vertex_ai, "vertex_ai"], do: "gcp.vertex_ai"
  defp provider(value) when value in [:mistral, "mistral"], do: "mistral_ai"
  defp provider(value), do: value

  defp attr(attrs, _, value) when value in [nil, false, true], do: attrs
  defp attr(attrs, _, value) when is_integer(value) and value > 0x7FFF_FFFF_FFFF_FFFF, do: attrs
  defp attr(attrs, key, value), do: [%{key: key, value: any_value(value)} | attrs]

  defp any_value(n) when is_integer(n), do: %{intValue: Integer.to_string(n)}
  defp any_value(n) when is_float(n), do: %{doubleValue: n}
  defp any_value(text), do: %{stringValue: to_string(text)}
end
