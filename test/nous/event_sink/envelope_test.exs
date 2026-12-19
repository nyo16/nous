defmodule Nous.EventSink.EnvelopeTest do
  use ExUnit.Case, async: true

  alias Nous.EventSink.Envelope

  test "content, identifiers and exception data cannot cross through either map" do
    private = %{
      user_id: 42,
      session_id: "private-session",
      messages: [%{content: "prompt"}],
      message: "text",
      thought: "reasoning",
      arguments: %{key: "secret"},
      response: "response",
      result: "result",
      reason: "reason",
      error: RuntimeError.exception("exception"),
      stacktrace: [{__MODULE__, :call, [], []}],
      api_key: "secret",
      unknown_counter: 123
    }

    event =
      Envelope.telemetry(
        [:nous, :agent, :run, :exception],
        Map.merge(private, %{duration: 500, count: "secret"}),
        Map.merge(private, %{kind: :error, agent_name: "planner", trace_id: "trace-1"})
      )

    assert event.name == "nous.agent.run.exception"
    assert event.measurements == %{duration: 500}
    assert event.metadata == %{kind: "error", agent_name: "planner", trace_id: "trace-1"}
  end

  test "typed fields discard malformed values without inspecting or stringifying them" do
    event =
      Envelope.telemetry(
        [:nous, :agent, :model, :stop],
        %{duration: Integer.pow(2, 100), time_to_first_token: 4, output_tokens: 12},
        %{
          model_name: <<255>>,
          agent_name: String.duplicate("a", 129),
          model_provider: :anthropic,
          active_model_name: "private\ntext",
          iteration: "sensitive",
          fallback_used: false,
          finish_reason: "secret",
          kind: "exception-message",
          trace_id: %{secret: 123},
          tool_call_id: self(),
          parent_tool_call_id: "person@example.org",
          stream: :secret
        }
      )

    assert event.measurements == %{time_to_first_token: 4, output_tokens: 12}
    assert event.metadata == %{model_provider: "anthropic", fallback_used: false}
    malformed = Envelope.telemetry([:nous, :tool, :timeout], 1, [])
    assert %{metadata: %{}, measurements: %{}} = malformed
  end

  test "session correlation retains only opaque IDs without pinning a large response" do
    response = String.duplicate("x", 4096)
    call_id = binary_part(response, 0, 96)

    scope = %{
      trace_id: "trace-1",
      agent_run_id: "run-2",
      parent_agent_run_id: "run-1",
      tool_call_id: call_id,
      parent_tool_call_id: nil,
      session_id: "private-session",
      agent_name: "planner"
    }

    ids = Envelope.correlation(scope)
    assert ids == Map.take(scope, [:trace_id, :agent_run_id, :parent_agent_run_id, :tool_call_id])
    assert :binary.referenced_byte_size(ids.tool_call_id) == byte_size(call_id)
    assert Envelope.correlation(nil) == %{}
  end

  test "a model's unrecognized tool name is content, not an executor label" do
    data = %{tool_name: "secret", outcome: :not_found}
    event = Envelope.telemetry([:nous, :agent, :tool_call, :stop], %{}, data)
    assert event.metadata == %{outcome: "not_found"}

    executed = Envelope.telemetry([:nous, :tool, :execute, :start], %{}, %{tool_name: "search"})
    assert executed.metadata == %{tool_name: "search"}
  end

  test "Eval retains simulator linkage and coverage without forwarding free-form reasons" do
    turn =
      Envelope.telemetry([:nous, :eval, :sim, :turn], %{input_tokens: 3}, %{
        sim_trace_id: "sim-1",
        message: "private",
        thought: "private",
        source: :llm,
        sent: false
      })

    assert turn.metadata == %{sim_trace_id: "sim-1", source: "llm", sent: false}

    window = Envelope.telemetry([:nous, :eval, :online, :window], %{lost: 1, sampled: 3}, nil)
    assert window.measurements == %{lost: 1, sampled: 3}

    name = [:nous, :eval, :online, :dropped]
    assert Envelope.telemetry(name, %{}, %{reason: :queue}).metadata == %{reason: "queue"}
    assert Envelope.telemetry(name, %{}, %{reason: "private"}).metadata == %{}
  end
end
