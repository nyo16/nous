defmodule Nous.Docs.SessionsGuideTest do
  # async: false: runs started by Nous.AgentServer resolve the model dispatcher
  # from application env, which is global.
  use ExUnit.Case, async: false

  alias Nous.{AgentDynamicSupervisor, AgentRegistry, AgentServer, Message, Usage}
  alias Nous.Test.ScriptedDispatcher

  @moduletag :capture_log

  defmodule Model do
    @moduledoc false

    def request(_model, messages, _settings) do
      case List.last(messages) do
        %Message{role: :tool, content: result} ->
          ScriptedDispatcher.text("The answer is #{result}.")

        %Message{content: "use the tool"} ->
          ScriptedDispatcher.tool_calls([{"lookup", %{}}])

        %Message{content: "fail"} ->
          ScriptedDispatcher.model_error("provider down")

        %Message{content: "wait"} ->
          send(Nous.Docs.SessionsGuideTest, :request_started)

          receive do
            :release -> ScriptedDispatcher.text("late answer")
          after
            5_000 -> ScriptedDispatcher.model_error("cancellation timed out")
          end

        %Message{content: "What was my first message?"} ->
          ScriptedDispatcher.text(ScriptedDispatcher.user_text(messages))

        %Message{} ->
          ScriptedDispatcher.text("Noted.")
      end
    end

    def request_stream(_model, _messages, _settings), do: {:error, :not_supported}
    def count_tokens(_messages), do: 0
  end

  # A completion broadcast is not a persistence acknowledgement.
  defmodule NotifyingETS do
    @moduledoc false
    @behaviour Nous.Persistence

    @impl true
    def save(id, data) do
      :ok = Nous.Persistence.ETS.save(id, data)
      send(Nous.Docs.SessionsGuideTest, {:saved, id})
      :ok
    end

    @impl true
    defdelegate load(id), to: Nous.Persistence.ETS

    @impl true
    defdelegate delete(id), to: Nous.Persistence.ETS

    @impl true
    defdelegate list(), to: Nous.Persistence.ETS
  end

  setup do
    Process.register(self(), __MODULE__)
    pubsub = __MODULE__.PubSub
    start_supervised!({Phoenix.PubSub, name: pubsub})

    session_id = "sessions-guide-#{System.unique_integer([:positive])}"
    :ok = Phoenix.PubSub.subscribe(pubsub, Nous.PubSub.agent_topic(session_id))

    previous = Application.fetch_env(:nous, :model_dispatcher)

    on_exit(fn ->
      case previous do
        {:ok, dispatcher} -> Application.put_env(:nous, :model_dispatcher, dispatcher)
        :error -> Application.delete_env(:nous, :model_dispatcher)
      end
    end)

    Application.put_env(:nous, :model_dispatcher, Model)
    on_exit(fn -> AgentDynamicSupervisor.stop_agent(session_id) end)

    %{pubsub: pubsub, session_id: session_id}
  end

  defp config(extra \\ %{}) do
    Map.merge(%{model: "openai:gpt-4o-mini", instructions: "Be brief."}, extra)
  end

  test "a subscriber sees the documented messages for a turn", ctx do
    lookup = Nous.Tool.from_function(fn _ctx, _args -> {:ok, "42"} end, name: "lookup")

    {:ok, pid} =
      AgentDynamicSupervisor.start_agent(ctx.session_id, config(%{tools: [lookup]}),
        pubsub: ctx.pubsub
      )

    assert {:ok, ^pid} = AgentRegistry.lookup(ctx.session_id)

    :ok = AgentServer.followup(pid, "use the tool")

    assert_receive {:agent_status, :thinking}, 1000
    assert_receive {:tool_call, %{id: call_id, name: "lookup"}}, 1000
    assert_receive {:tool_result, %{id: ^call_id, name: "lookup", result: "42"}}, 1000
    assert_receive {:agent_response, "The answer is 42."}, 1000

    assert_receive {:agent_complete, result}, 1000
    assert %{output: "The answer is 42.", usage: %Usage{}, context: context} = result
    assert List.last(context.messages).content == result.output

    :ok = AgentServer.followup(pid, "fail")
    assert_receive {:agent_error, reason}, 1000
    assert reason =~ "provider down"
  end

  test "an injected note stays idle until steering wakes the session", ctx do
    {:ok, pid} = AgentDynamicSupervisor.start_agent(ctx.session_id, config(), pubsub: ctx.pubsub)

    :ok = AgentServer.inject(pid, "The vet is closed on Tuesdays.")
    assert {:ok, :no_execution} = AgentServer.cancel_execution(pid)
    :ok = AgentServer.steer(pid, "What was my first message?")

    assert_receive {:agent_complete, %{output: "The vet is closed on Tuesdays."}}, 1000
  end

  test "cancelling an active request leaves the session available for another turn", ctx do
    {:ok, pid} = AgentDynamicSupervisor.start_agent(ctx.session_id, config(), pubsub: ctx.pubsub)

    :ok = AgentServer.send_message(pid, "wait")
    assert_receive :request_started, 1000
    assert {:ok, :cancelled} = AgentServer.cancel_execution(pid)
    assert_receive {:agent_cancelled, _reason}, 1000

    :ok = AgentServer.followup(pid, "new question")
    assert_receive {:agent_complete, %{output: "Noted."}}, 1000
  end

  test "a persisted session resumes under the same id after it is stopped", ctx do
    id = ctx.session_id
    opts = [pubsub: ctx.pubsub, persistence: NotifyingETS]
    on_exit(fn -> NotifyingETS.delete(id) end)

    {:ok, pid} = AgentDynamicSupervisor.start_agent(id, config(), opts)
    :ok = AgentServer.followup(pid, "My cat is Iris.")
    assert_receive {:agent_complete, %{output: "Noted."}}, 1000
    assert_receive {:saved, ^id}, 1000

    :ok = AgentDynamicSupervisor.stop_agent(id)
    assert {:error, :not_found} = AgentDynamicSupervisor.find_agent(id)

    {:ok, resumed} = AgentDynamicSupervisor.start_agent(id, config(), opts)
    :ok = AgentServer.followup(resumed, "What was my first message?")
    assert_receive {:agent_complete, %{output: "My cat is Iris."}}, 1000
    assert_receive {:saved, ^id}, 1000
  end
end
