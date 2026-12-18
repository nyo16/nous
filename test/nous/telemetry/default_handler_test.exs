defmodule Nous.Telemetry.DefaultHandlerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Nous.Telemetry

  setup do
    original = Telemetry.detach_default_handler()

    on_exit(fn ->
      Telemetry.detach_default_handler()
      if original == :ok, do: Telemetry.attach_default_handler()
    end)

    :ok = Telemetry.attach_default_handler()
  end

  test "the default handler remains attached after the entire catalog is emitted" do
    measurements = %{
      duration: System.convert_time_unit(12, :millisecond, :native),
      total_tokens: 47,
      tool_calls: 2,
      iterations: 3,
      keys_updated: 1,
      timeout: 100
    }

    metadata = %{
      agent_name: "catalog",
      model_provider: :openai,
      model_name: "scripted",
      provider: :openai,
      reason: :unavailable,
      iteration: 2,
      max_iterations: 5,
      tool_calls: 1,
      needs_response: true,
      tool_name: "lookup",
      attempt: 1,
      success: true,
      will_retry: false,
      keys: [:answer],
      callback_type: :on_tool_response
    }

    subscribed = subscriptions()
    assert [:nous, :agent, :run, :start] in subscribed
    assert [:nous, :tool, :timeout] in subscribed

    log =
      capture_log(fn ->
        for event <- Telemetry.events() do
          :telemetry.execute(event, measurements, metadata)
        end
      end)

    assert subscriptions() == subscribed
    assert log =~ "catalog"
    assert log =~ "lookup"
  end

  defp subscriptions do
    for event <- Telemetry.events(),
        Enum.any?(:telemetry.list_handlers(event), &(&1.id == "nous-default-handler")),
        into: MapSet.new(),
        do: event
  end
end
