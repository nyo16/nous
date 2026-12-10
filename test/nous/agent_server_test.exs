# Persistence backend that blocks on a rendezvous gate before delegating to the
# ETS backend, used to prove the agent server doesn't block its mailbox while a
# save is actively in flight.
defmodule Nous.AgentServerTest.SlowPersistence do
  @behaviour Nous.Persistence

  @gate_key {__MODULE__, :gate_pid}

  # Register the test process as gatekeeper: save/2 notifies it with
  # `{:save_started, saver_pid}` and blocks until it receives `:release_save`.
  def gate_saves(pid), do: :persistent_term.put(@gate_key, pid)
  def clear_gate, do: :persistent_term.erase(@gate_key)

  @impl true
  def save(session_id, data) do
    case :persistent_term.get(@gate_key, nil) do
      nil ->
        :ok

      test_pid ->
        send(test_pid, {:save_started, self()})

        receive do
          :release_save -> :ok
        after
          5_000 -> raise "SlowPersistence gate timed out waiting for :release_save"
        end
    end

    Nous.Persistence.ETS.save(session_id, data)
  end

  @impl true
  def load(session_id), do: Nous.Persistence.ETS.load(session_id)

  @impl true
  def delete(session_id), do: Nous.Persistence.ETS.delete(session_id)

  @impl true
  def list, do: Nous.Persistence.ETS.list()
end

defmodule Nous.AgentServerTest do
  use ExUnit.Case, async: false

  alias Nous.AgentServer
  alias Nous.Agent.Context
  alias Nous.Message
  alias Nous.Persistence.ETS, as: PersistenceETS
  alias Nous.AgentServerTest.SlowPersistence

  # Poll until `fun` returns truthy (async saves run in a supervised Task now).
  defp eventually(fun, retries \\ 50, delay \\ 20) do
    cond do
      fun.() ->
        true

      retries == 0 ->
        false

      true ->
        Process.sleep(delay)
        eventually(fun, retries - 1, delay)
    end
  end

  # What a consumer of the persisted blob can observe: the transcript the
  # loader derives from it. v3 blobs carry events only, so the blob's own
  # shape is not the contract — the round-trip is.
  defp persisted_contents(backend, session_id) do
    with {:ok, data} <- backend.load(session_id),
         {:ok, ctx} <- Context.deserialize(data) do
      {:ok, Enum.map(ctx.messages, & &1.content)}
    end
  end

  @agent_config %{
    model: "openai:gpt-4",
    instructions: "Be helpful",
    tools: [],
    type: :standard
  }

  setup do
    # Ensure persistence ETS table is clean (table is :protected; clear via owner)
    PersistenceETS.clear()
    :ok
  end

  describe "start_link/1 and init" do
    test "starts with required options" do
      {:ok, pid} =
        AgentServer.start_link(
          session_id: "test_init_#{System.unique_integer([:positive])}",
          agent_config: @agent_config,
          pubsub: nil,
          inactivity_timeout: :infinity
        )

      assert Process.alive?(pid)
      GenServer.stop(pid)
    end

    test "initializes context with system prompt and agent_name" do
      session_id = "test_ctx_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          inactivity_timeout: :infinity
        )

      ctx = AgentServer.get_context(pid)
      assert ctx.system_prompt == "Be helpful"
      assert ctx.agent_name == "agent_server_#{session_id}"
      GenServer.stop(pid)
    end

    test "initializes with deps from agent_config" do
      session_id = "test_deps_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: Map.put(@agent_config, :deps, %{user_id: "u123"}),
          pubsub: nil,
          inactivity_timeout: :infinity
        )

      ctx = AgentServer.get_context(pid)
      assert ctx.deps[:user_id] == "u123"
      GenServer.stop(pid)
    end

    test "loads persisted context on init" do
      session_id = "test_persist_load_#{System.unique_integer([:positive])}"

      # Pre-save a context to persistence
      ctx =
        Context.new(system_prompt: "Restored prompt", agent_name: "restored_agent")
        |> Context.add_message(Message.user("Previously saved"))

      data = Context.serialize(ctx)
      PersistenceETS.save(session_id, data)

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          persistence: PersistenceETS,
          inactivity_timeout: :infinity
        )

      loaded_ctx = AgentServer.get_context(pid)
      assert loaded_ctx.system_prompt == "Restored prompt"
      assert [%{role: :user, content: "Previously saved"}] = loaded_ctx.messages
      GenServer.stop(pid)
    end

    test "refuses a :max_iterations that would disable the iteration cap" do
      Process.flag(:trap_exit, true)

      for bad <- [nil, 0, -1, "15"] do
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {%ArgumentError{message: message}, _stack}} =
                   AgentServer.start_link(
                     session_id: "test_bad_iter_#{System.unique_integer([:positive])}",
                     agent_config: Map.put(@agent_config, :max_iterations, bad),
                     pubsub: nil,
                     inactivity_timeout: :infinity
                   )

          assert message =~ ":max_iterations"
        end)
      end
    end
  end

  describe "get_context/1 and get_history/1" do
    test "returns initial empty state" do
      session_id = "test_empty_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          inactivity_timeout: :infinity
        )

      ctx = AgentServer.get_context(pid)
      assert ctx.messages == []

      history = AgentServer.get_history(pid)
      assert history == []
      GenServer.stop(pid)
    end
  end

  describe "task generation (regression for silent message loss)" do
    test "stale :agent_response_ready (gen 0) is discarded after clear_history" do
      session_id = "test_stale_resp_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          inactivity_timeout: :infinity
        )

      # Simulate: a fresh server (generation 0) where clear_history bumps
      # the generation, then a *stale* :agent_response_ready from a now-
      # cancelled task arrives. Without generation tagging this would
      # clobber the cleared context.
      AgentServer.clear_history(pid)

      stale_ctx =
        Context.new(system_prompt: "Be helpful")
        |> Context.add_message(Message.user("STALE - should be discarded"))

      send(pid, {:agent_response_ready, 0, stale_ctx, nil})

      # No sleeps: clear_history (cast) and the response_ready (info) are sent
      # from this process in order, so FIFO message delivery guarantees the
      # generation is bumped before the stale reply is handled. get_context is a
      # call, so it is processed after both — its return proves they ran.
      ctx = AgentServer.get_context(pid)
      assert ctx.messages == [], "stale response from gen 0 should not have re-populated context"
      GenServer.stop(pid)
    end
  end

  describe "clear_history/1" do
    test "resets messages while preserving deps and system_prompt" do
      session_id = "test_clear_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: Map.put(@agent_config, :deps, %{user_id: "u456"}),
          pubsub: nil,
          inactivity_timeout: :infinity
        )

      # Manually inject a message into context via internal state
      # We send context via the response_ready message
      ctx = AgentServer.get_context(pid)
      ctx = Context.add_message(ctx, Message.user("Hello"))
      ctx = Context.add_message(ctx, Message.assistant("Hi!"))
      send(pid, {:agent_response_ready, 0, ctx, nil})

      # get_history is a call, processed after the response_ready info message
      # (FIFO from this process) — no sleep needed.
      assert length(AgentServer.get_history(pid)) == 2

      # Clear history
      AgentServer.clear_history(pid)

      # Messages should be empty, deps preserved
      ctx = AgentServer.get_context(pid)
      assert ctx.messages == []
      assert ctx.deps[:user_id] == "u456"
      assert ctx.system_prompt == "Be helpful"
      GenServer.stop(pid)
    end

    test "syncs with persistence after clearing" do
      session_id = "test_clear_persist_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          persistence: PersistenceETS,
          inactivity_timeout: :infinity
        )

      # Inject messages via the (now async) response-ready save path.
      ctx = AgentServer.get_context(pid)
      ctx = Context.add_message(ctx, Message.user("Pre-clear"))
      send(pid, {:agent_response_ready, 0, ctx, nil})

      # The save runs in a supervised Task now, so poll until it lands.
      assert eventually(fn ->
               persisted_contents(PersistenceETS, session_id) == {:ok, ["Pre-clear"]}
             end)

      # Clear (also persists asynchronously).
      AgentServer.clear_history(pid)

      # Persistence should converge to empty messages.
      assert eventually(fn -> persisted_contents(PersistenceETS, session_id) == {:ok, []} end)
      GenServer.stop(pid)
    end

    test "does not block the GenServer while a slow backend persists" do
      session_id = "test_slow_persist_#{System.unique_integer([:positive])}"

      SlowPersistence.gate_saves(self())
      on_exit(fn -> SlowPersistence.clear_gate() end)

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          persistence: SlowPersistence,
          inactivity_timeout: :infinity
        )

      ctx = AgentServer.get_context(pid)
      ctx = Context.add_message(ctx, Message.user("Hello"))

      # Trigger a save via the response-ready path; SlowPersistence blocks on
      # the gate so we prove get_context/1 responds while the write is in flight.
      send(pid, {:agent_response_ready, 0, ctx, nil})

      assert_receive {:save_started, saver_pid}, 1_000
      assert saver_pid != pid

      # If persistence ran on the GenServer process, this call would block until
      # the gate timed out because the save is still held open here.
      assert %Context{messages: [%Message{content: "Hello"}]} = AgentServer.get_context(pid)
      assert SlowPersistence.load(session_id) == {:error, :not_found}

      send(saver_pid, :release_save)

      # Once released, the save lands.
      assert eventually(fn ->
               persisted_contents(SlowPersistence, session_id) == {:ok, ["Hello"]}
             end)

      GenServer.stop(pid)
    end
  end

  describe "cancel_execution/1" do
    test "returns :no_execution when nothing is running" do
      session_id = "test_cancel_idle_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          inactivity_timeout: :infinity
        )

      assert {:ok, :no_execution} = AgentServer.cancel_execution(pid)
      GenServer.stop(pid)
    end
  end

  describe "save_context/1" do
    test "saves to persistence backend" do
      session_id = "test_save_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          persistence: PersistenceETS,
          inactivity_timeout: :infinity
        )

      assert :ok = AgentServer.save_context(pid)

      {:ok, data} = PersistenceETS.load(session_id)
      assert {:ok, %Context{system_prompt: "Be helpful"}} = Context.deserialize(data)
      GenServer.stop(pid)
    end

    test "returns error when no persistence configured" do
      session_id = "test_no_persist_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          inactivity_timeout: :infinity
        )

      assert {:error, :no_persistence} = AgentServer.save_context(pid)
      GenServer.stop(pid)
    end

    test "serializes and writes off the GenServer, but stays synchronous (P-2)" do
      session_id = "test_save_offload_#{System.unique_integer([:positive])}"

      SlowPersistence.gate_saves(self())
      on_exit(fn -> SlowPersistence.clear_gate() end)

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          persistence: SlowPersistence,
          inactivity_timeout: :infinity
        )

      saver = Task.async(fn -> AgentServer.save_context(pid) end)

      # The backend announced the write started and is now blocked on our gate.
      assert_receive {:save_started, saver_pid}, 1_000
      assert saver_pid != pid

      # The GenServer mailbox stays responsive while save_context/1 is blocked.
      assert %Context{system_prompt: "Be helpful"} = AgentServer.get_context(pid)

      # The caller's contract is unchanged: :ok does not come back until the
      # backend write has actually landed.
      assert Task.yield(saver, 20) == nil

      send(saver_pid, :release_save)

      assert :ok = Task.await(saver, 5_000)
      assert {:ok, %{version: 4}} = SlowPersistence.load(session_id)

      GenServer.stop(pid)
    end
  end

  describe "load_context/2" do
    test "loads and replaces current context" do
      session_id = "test_load_#{System.unique_integer([:positive])}"

      # Pre-save a context
      ctx =
        Context.new(system_prompt: "Loaded prompt")
        |> Context.add_message(Message.user("Loaded message"))

      PersistenceETS.save(session_id, Context.serialize(ctx))

      {:ok, pid} =
        AgentServer.start_link(
          session_id: "test_load_server_#{System.unique_integer([:positive])}",
          agent_config: @agent_config,
          pubsub: nil,
          persistence: PersistenceETS,
          inactivity_timeout: :infinity
        )

      assert :ok = AgentServer.load_context(pid, session_id)

      loaded = AgentServer.get_context(pid)
      assert loaded.system_prompt == "Loaded prompt"
      assert [%{role: :user, content: "Loaded message"}] = loaded.messages
      GenServer.stop(pid)
    end

    test "returns error for missing session" do
      session_id = "test_load_missing_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          persistence: PersistenceETS,
          inactivity_timeout: :infinity
        )

      assert {:error, :not_found} = AgentServer.load_context(pid, "nonexistent")
      GenServer.stop(pid)
    end

    test "returns error when no persistence configured" do
      session_id = "test_load_no_persist_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          inactivity_timeout: :infinity
        )

      assert {:error, :no_persistence} = AgentServer.load_context(pid, "any")
      GenServer.stop(pid)
    end
  end

  describe "persistence auto-save on agent response" do
    test "saves context when agent_response_ready is received" do
      session_id = "test_auto_save_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          persistence: PersistenceETS,
          inactivity_timeout: :infinity
        )

      # Simulate agent response completing
      ctx =
        Context.new(system_prompt: "Be helpful")
        |> Context.add_message(Message.user("Hello"))
        |> Context.add_message(Message.assistant("Hi!"))

      send(pid, {:agent_response_ready, 0, ctx, nil})

      # The save now runs in a supervised Task (off the mailbox), so poll until
      # it lands instead of assuming it completed by the next call.
      assert eventually(fn ->
               persisted_contents(PersistenceETS, session_id) == {:ok, ["Hello", "Hi!"]}
             end)

      GenServer.stop(pid)
    end
  end

  describe "inactivity timeout" do
    test "terminates after timeout" do
      session_id = "test_inactivity_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          inactivity_timeout: 100
        )

      ref = Process.monitor(pid)
      assert Process.alive?(pid)

      # The assertion is that the inactivity timer fires at all, not that it
      # fires promptly — so give it real headroom. At 500ms against a 100ms
      # timeout this raced on a loaded runner, with the :DOWN arriving just
      # after the deadline.
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
    end

    test "does not terminate when set to infinity" do
      session_id = "test_no_inactivity_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          inactivity_timeout: :infinity
        )

      # Assert the server does NOT terminate within the window. refute_receive
      # is deterministic where a bare sleep is not: it fails fast if a :DOWN
      # arrives and otherwise blocks exactly the timeout.
      ref = Process.monitor(pid)
      refute_receive {:DOWN, ^ref, :process, ^pid, _}, 200
      assert Process.alive?(pid)
      Process.demonitor(ref, [:flush])
      GenServer.stop(pid)
    end
  end

  describe "event forwarding" do
    test "handles agent events without crashing" do
      session_id = "test_events_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          pubsub: nil,
          inactivity_timeout: :infinity
        )

      # Send various agent events — should not crash
      send(pid, {:agent_delta, "chunk"})
      send(pid, {:tool_call, %{name: "test"}})
      send(pid, {:tool_result, %{result: "ok"}})
      send(pid, {:agent_complete, %{output: "done"}})
      send(pid, {:agent_error, "something went wrong"})
      send(pid, {:agent_start, %{}})
      send(pid, {:agent_message, %{}})
      send(pid, {:agent_task_completed, :error})
      send(pid, {:unknown_event, "ignored"})

      # A call serializes after all the info messages above; if any had crashed
      # the server, this would exit. Returning a context proves it processed them
      # all and is alive — deterministic, no sleep.
      assert AgentServer.get_context(pid)
      assert Process.alive?(pid)
      GenServer.stop(pid)
    end
  end

  describe "pubsub self-amplification" do
    @describetag :pubsub

    setup do
      name = :"AgentServerTest.PubSub#{System.unique_integer([:positive])}"
      start_supervised!({Phoenix.PubSub, name: name})

      previous = Application.fetch_env(:nous, :pubsub)
      Application.put_env(:nous, :pubsub, name)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:nous, :pubsub, value)
          :error -> Application.delete_env(:nous, :pubsub)
        end
      end)

      %{pubsub: name}
    end

    # Regression: `init/1` subscribes the server to the very topic it publishes
    # on, and `Phoenix.PubSub.broadcast/3` does not exclude the sender. When the
    # runner-notification `handle_info` clauses re-broadcast, the server received
    # its own message and republished it forever — an idle agent pinned a core
    # and every subscriber got unbounded duplicates. The clauses must drain, not
    # publish.
    test "a runner notification is not re-published to the agent topic", %{pubsub: pubsub} do
      session_id = "test_no_amplify_#{System.unique_integer([:positive])}"
      topic = Nous.PubSub.agent_topic(session_id)
      :ok = Nous.PubSub.subscribe(pubsub, topic)

      {:ok, pid} =
        AgentServer.start_link(
          session_id: session_id,
          agent_config: @agent_config,
          inactivity_timeout: :infinity
        )

      # Exactly what Nous.AgentRunner sends to `notify_pid`.
      send(pid, {:agent_delta, "chunk"})
      send(pid, {:agent_complete, %{output: "done"}})
      send(pid, {:agent_error, "boom"})

      # Serializes after the three casts above.
      assert AgentServer.get_context(pid)

      refute_receive {:agent_delta, _}, 100
      refute_receive {:agent_complete, _}, 100
      refute_receive {:agent_error, _}, 100

      # And the server is not spinning on its own traffic.
      assert {:message_queue_len, 0} = Process.info(pid, :message_queue_len)

      GenServer.stop(pid)
    end
  end
end
