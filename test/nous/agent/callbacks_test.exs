defmodule Nous.Agent.CallbacksTest do
  use ExUnit.Case, async: true

  alias Nous.Agent.{Callbacks, Context}

  # The examples use bare `Callbacks`/`Context`, which resolve only through
  # the aliases above.
  doctest Callbacks

  test "streaming deltas are delivered without emitting per-token callback telemetry" do
    id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        id,
        [:nous, :callback, :execute],
        &__MODULE__.capture_callback/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(id) end)
    ctx = Context.new(notify_pid: self())
    Callbacks.execute(ctx, :on_llm_new_delta, "hello")
    Callbacks.execute(ctx, :on_llm_new_thinking_delta, "thinking")
    Callbacks.execute(ctx, :on_agent_complete, %{output: "hello"})

    assert_received {:agent_delta, "hello"}
    assert_received {:agent_thinking, "thinking"}
    assert_received {:callback, :on_agent_complete}
    refute_received {:callback, _}
  end

  def capture_callback(_event, _measurements, metadata, pid) do
    if self() == pid, do: send(pid, {:callback, metadata.callback_type})
  end
end
