defmodule Nous.Monitoring.OTLPTest do
  use ExUnit.Case, async: true

  alias Nous.Monitoring.OTLP
  alias Nous.Usage

  @event %{
    trace_id: "0123456789abcdef0123456789abcdef",
    run_id: "1234567890abcdef",
    parent: nil,
    agent: "helper",
    provider: :openai,
    model: "gpt-4o-mini",
    tool: :lookup,
    start: System.convert_time_unit(1_700_000_000, :second, :native),
    time: System.convert_time_unit(1_700_000_001, :second, :native),
    session: nil,
    failure: nil,
    usage: %{input_tokens: 1, output_tokens: 0, total_tokens: 1, requests: 1}
  }

  defp span(type, overrides \\ %{}, backend \\ :otlp) do
    event = @event |> Map.merge(overrides) |> Map.put(:type, type)
    payload = event |> OTLP.payload(backend) |> Jason.encode!() |> Jason.decode!()
    %{"resourceSpans" => [%{"scopeSpans" => [%{"spans" => [span]}]}]} = payload
    attributes = Map.new(span["attributes"], &{&1["key"], &1["value"]})
    {span, attributes}
  end

  test "a native run ID anchors child spans without repeating generation usage" do
    {run, attrs} = span(:run)
    assert run["traceId"] == @event.trace_id
    assert run["spanId"] == @event.run_id
    refute Map.has_key?(run, "parentSpanId")
    assert run["name"] == "invoke_agent helper"
    assert run["kind"] == 1
    assert run["startTimeUnixNano"] == "1700000000000000000"
    assert run["endTimeUnixNano"] == "1700000001000000000"
    assert attrs["nous.agent.requests"] == %{"intValue" => "1"}
    refute Enum.any?(Map.keys(attrs), &String.starts_with?(&1, "gen_ai.usage."))

    {model, attrs} = span(:model)
    assert model["parentSpanId"] == run["spanId"]
    assert model["kind"] == 3
    assert model["status"] == %{"code" => 1}
    assert attrs["gen_ai.provider.name"] == %{"stringValue" => "openai"}
    assert attrs["gen_ai.usage.output_tokens"] == %{"intValue" => "0"}
    {:ok, price} = Usage.cost(%Usage{input_tokens: 1}, "openai:gpt-4o-mini")
    assert attrs["gen_ai.usage.cost"] == %{"doubleValue" => price.total}
    refute Map.has_key?(attrs, "langfuse.observation.type")
    refute Map.has_key?(attrs, "gen_ai.conversation.id")
  end

  test "custom and all-zero IDs resolve to nonzero hex across nested runs and calls" do
    root = %{trace_id: String.duplicate("0", 32), run_id: "custom:run"}
    child = %{trace_id: root.trace_id, run_id: String.duplicate("0", 16), parent: root.run_id}
    {run, _} = span(:run, root)
    {nested, _} = span(:run, child)
    {call, _} = span(:tool_call, child)
    {another, _} = span(:tool_call, child)

    assert run["traceId"] =~ ~r/\A[0-9a-f]{32}\z/
    refute run["traceId"] == root.trace_id
    assert run["traceId"] == nested["traceId"]
    assert nested["traceId"] == call["traceId"]
    assert nested["parentSpanId"] == run["spanId"]
    assert call["parentSpanId"] == nested["spanId"]
    refute call["spanId"] == another["spanId"]

    for span <- [run, nested, call] do
      assert span["spanId"] =~ ~r/\A[0-9a-f]{16}\z/
      refute span["spanId"] == child.run_id
    end
  end

  test "Langfuse observations share a pseudonym and report only the safe failure kind" do
    session = String.duplicate("a", 64)
    event = %{session: session, failure: :timeout, reason: "private", arguments: "private"}

    for {type, observation} <- [run: "agent", model: "generation", tool_call: "tool"] do
      {span, attrs} = span(type, event, :langfuse)
      assert attrs["langfuse.observation.type"] == %{"stringValue" => observation}
      assert attrs["gen_ai.conversation.id"] == %{"stringValue" => session}
      assert attrs["error.type"] == %{"stringValue" => "timeout"}
      assert span["status"] == %{"code" => 2}
      refute Jason.encode!(span) =~ "private"
    end
  end

  test "only disjoint cache counters increase input and total; unknown prices are absent" do
    usage = Map.merge(@event.usage, %{cache_creation_input_tokens: 2, cache_read_input_tokens: 3})
    {_, attrs} = span(:model, %{usage: usage, provider: :anthropic, model: "unknown"})
    assert attrs["gen_ai.usage.input_tokens"] == %{"intValue" => "6"}
    assert attrs["gen_ai.usage.total_tokens"] == %{"intValue" => "6"}
    assert attrs["gen_ai.usage.cache_read.input_tokens"] == %{"intValue" => "3"}
    refute Map.has_key?(attrs, "gen_ai.usage.cost")

    usage = %{input_tokens: 9, cache_read_input_tokens: 3}
    {_, attrs} = span(:model, %{usage: usage, provider: :gemini})
    assert attrs["gen_ai.usage.input_tokens"] == %{"intValue" => "9"}
    refute Map.has_key?(attrs, "gen_ai.usage.total_tokens")
  end
end
