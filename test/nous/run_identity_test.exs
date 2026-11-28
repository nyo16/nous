defmodule Nous.RunIdentityTest do
  use ExUnit.Case, async: false

  alias Nous.{AgentServer, Message, ModelDispatcher, RunContext, Usage}
  alias Nous.Agent.Context
  alias Nous.Memory.{Entry, Store.ETS}
  alias Nous.Plugins.{Memory, SubAgent}
  alias Nous.Tool.ContextUpdate

  @moduletag :capture_log
  @alice %{tenant_id: "acme", user_id: "alice", access_token: "host-only-secret"}

  defmodule Probe do
    @behaviour Nous.Plugin
    def before_run(_, ctx) do
      send(ctx.deps.observer, {:bound, Context.to_run_context(ctx)})
      ctx
    end
  end

  defmodule Model do
    def request(_, messages, _) do
      # Echo the visible messages to let the test inspect memory injection
      # without the model introducing its own facts.
      reply = Enum.map_join(messages, "\n", &Message.extract_text/1)
      {:ok, Message.assistant(reply, metadata: %{usage: %Usage{}})}
    end

    def request_stream(_, _, _), do: {:ok, [{:text_delta, "ok"}, {:finish, "stop"}]}
    def count_tokens(_), do: 0
  end

  defmodule Connection do
    def connect(%{principal: %{user_id: "alice"}}), do: {:ok, {__MODULE__, nil}}

    def list_tools(_, nil),
      do: {:ok, [%{"name" => "read", "inputSchema" => %{"type" => "object"}}], nil}
  end

  defmodule DelegationModel do
    def request(_, messages, _) do
      prompt =
        messages |> Enum.filter(&(&1.role == :user)) |> List.last() |> Message.extract_text()

      child = %{"template" => "child", "task" => "child tool"}

      {tool, args} =
        case prompt do
          "delegate" -> {"delegate_task", child}
          "parallel" -> {"spawn_agents", %{"tasks" => [child]}}
          "child tool" -> {"docs__read", %{}}
        end

      if Enum.any?(messages, &(&1.role == :tool)) do
        {:ok, Message.assistant("done", metadata: %{usage: %Usage{}})}
      else
        {:ok,
         Message.assistant("",
           tool_calls: [%{id: "id", name: tool, arguments: args}],
           metadata: %{usage: %Usage{}}
         )}
      end
    end

    def request_stream(_, _, _), do: {:error, :not_supported}
    def count_tokens(_), do: 0
  end

  defmodule FailingConnection do
    def connect(%{deps: %{sub_agent_depth: 1, fault: :authorization_required}}),
      do: {:error, :authorization_required}

    def connect(%{deps: deps}), do: {:ok, {__MODULE__, deps.observer}}
    defdelegate list_tools(handle, cursor), to: Connection

    def call_tool(observer, "read", _) do
      send(observer, :remote_dispatched)
      {:error, :unknown_outcome}
    end
  end

  defmodule BlockingProbe do
    @behaviour Nous.Plugin
    def before_run(_, ctx) do
      send(ctx.deps.observer, {:before_reply, self()})

      receive do
        :finish -> ctx
      end
    end
  end

  defmodule BlockingRestore do
    def load("suspended") do
      send(Nous.RunIdentityTest.RestoreObserver, {:loading, self()})

      receive do
        {:loaded, snapshot} -> {:ok, snapshot}
      end
    end

    def load(_), do: {:error, :not_found}
  end

  defmodule NeverAccessStore do
    def init(_), do: raise("memory store accessed before authorization")
  end

  setup do
    ModelDispatcher.put_dispatcher(Model)
    :ok
  end

  defp agent(opts \\ []),
    do: Nous.new("openai:test", Keyword.merge([name: "Support", plugins: [Probe]], opts))

  defp scoped_opts, do: [principal: @alice, deps: %{observer: self()}]

  test "fresh prompts, message lists and streaming bind the principal before plugins" do
    for run <- [
          fn -> Nous.run(agent(), "hello", scoped_opts()) end,
          fn -> Nous.run(agent(), [messages: [Message.user("hello")]] ++ scoped_opts()) end,
          fn -> Nous.run_stream(agent(), "hello", scoped_opts()) end
        ] do
      assert {:ok, _} = run.()
      assert_receive {:bound, %RunContext{principal: @alice}}
    end
  end

  test "only the owner continues a scoped conversation, using fresh credentials" do
    assert {:ok, first} = Nous.run(agent(), "hello", scoped_opts())
    assert_receive {:bound, %RunContext{principal: @alice}}
    refute first.output =~ @alice.access_token
    assert first.context.principal == nil

    snapshot = Context.serialize(first.context)
    assert snapshot.version == 5
    assert snapshot.owner == Map.take(@alice, [:tenant_id, :user_id])
    refute inspect(snapshot) =~ @alice.access_token

    assert {:ok, restored} = snapshot |> JSON.encode!() |> JSON.decode!() |> Context.deserialize()
    assert {:error, :invalid_principal} = Context.deserialize(Map.delete(snapshot, :owner))
    refreshed = %{@alice | access_token: "fresh-secret"}

    for ctx <- [first.context, restored] do
      assert {:error, :principal_required} = Nous.run(agent(), "resume", context: ctx)

      assert {:error, :principal_mismatch} =
               Nous.run_stream(agent(), "resume",
                 context: ctx,
                 principal: %{@alice | tenant_id: "other"}
               )

      assert {:error, :principal_mismatch} =
               Nous.AgentRunner.run_with_context(agent(), ctx,
                 principal: %{@alice | user_id: "eve"}
               )

      refute_received {:bound, _}

      assert {:ok, resumed} =
               Nous.run(agent(), "resume",
                 context: ctx,
                 principal: refreshed,
                 deps: %{observer: self()}
               )

      assert_receive {:bound, %RunContext{principal: ^refreshed}}
      refute resumed.output =~ refreshed.access_token
    end
  end

  test "an authorized host can establish ownership of an ownerless snapshot" do
    ctx = Context.new(messages: [Message.user("legacy history")])
    {:ok, legacy} = ctx |> Context.serialize() |> Context.deserialize()
    agent = agent(plugins: [])
    assert {:ok, _} = Nous.run(agent, "unscoped", context: legacy)

    assert {:error, :context_owner_required} =
             Nous.run(agent, "resume", context: legacy, principal: @alice)

    assert {:ok, claimed} = Context.claim_owner(legacy, @alice)

    assert {:error, :principal_mismatch} =
             Context.claim_owner(claimed, %{@alice | user_id: "other"})

    assert {:ok, _} = Nous.run(agent, "resume", context: claimed, principal: @alice)
  end

  test "scoped memory fails before store access on absent identity and conflicting scope" do
    agent = agent(plugins: [Memory])
    config = %{scoped: true, store: NeverAccessStore}
    assert {:error, :principal_required} = Nous.run(agent, "go", deps: %{memory_config: config})

    for {field, bad} <- [namespace: "other", user_id: "eve"] do
      assert {:error, {:memory_scope_conflict, ^field}} =
               Nous.run(agent, "go",
                 principal: @alice,
                 deps: %{memory_config: Map.put(config, field, bad)}
               )
    end

    assert {:error, :invalid_principal} = Nous.run(agent, "go", principal: %{user_id: "alice"})
  end

  test "shared memory recalls across sessions and isolates equal user IDs and equal tenant IDs" do
    {:ok, store} = ETS.init([])
    agent = agent(plugins: [Memory])

    for {tenant, user, content} <- [
          {"acme", "alice", "language preference French"},
          {"acme", "eve", "language preference German"},
          {"other", "alice", "language preference Thai"}
        ] do
      entry =
        Entry.new(%{
          content: content,
          namespace: tenant,
          user_id: user,
          session_id: "earlier",
          agent_id: agent.name
        })

      assert {:ok, ^store} = ETS.store(store, entry)
    end

    for mode <- [:user, :agent, :global] do
      config = %{
        store: ETS,
        store_state: store,
        scoped: true,
        default_search_scope: mode,
        inject_min_score: 0.0
      }

      opts = [principal: @alice, deps: %{session_id: "new", memory_config: config}]
      assert {:ok, result} = Nous.run(agent, "language preference", opts)
      assert result.output =~ "French"
      refute result.output =~ "German"
      refute result.output =~ "Thai"
      refute Map.has_key?(Context.serialize(result.context).deps, :memory_config)
    end
  end

  test "repeating scoped memory options on a continuation keeps its live store" do
    agent = agent(plugins: [Memory])
    opts = [principal: @alice, deps: %{memory_config: %{store: ETS, scoped: true}}]
    assert {:ok, first} = Nous.run(agent, "first", opts)
    store = first.deps.memory_config.store_state

    assert {:ok, _} =
             ETS.store(
               store,
               Entry.new(%{
                 content: "language preference French",
                 namespace: "acme",
                 user_id: "alice",
                 agent_id: agent.name
               })
             )

    assert {:ok, next} =
             Nous.run(agent, "language preference", Keyword.put(opts, :context, first.context))

    assert next.deps.memory_config.store_state == store
    assert next.output =~ "French"
  end

  test "a scoped continuation can replace its memory store with configured defaults" do
    agent = agent(plugins: [Memory])
    opts = [principal: @alice, deps: %{memory_config: %{store: ETS, store_opts: [table: "old"]}}]
    assert {:ok, first} = Nous.run(agent, "first", opts)

    fresh_deps = %{memory_config: %{store: ETS, store_opts: [table: "new"]}}

    assert {:ok, next} =
             Nous.run(agent, "next", principal: @alice, context: first.context, deps: fresh_deps)

    refute next.deps.memory_config.store_state == first.deps.memory_config.store_state
    assert next.deps.memory_config.auto_inject
    assert next.deps.memory_config.user_id == "alice"
  end

  test "tool context updates cannot replace the caller, memory partition or MCP grants" do
    config = %{namespace: "acme", user_id: "alice", default_search_scope: :user, scoped: true}
    grants = %{"docs" => ["read"]}
    ctx = %{Context.new(deps: %{memory_config: config}) | principal: @alice, mcp_grants: grants}

    update =
      ContextUpdate.new()
      |> ContextUpdate.set(:principal, %{@alice | user_id: "eve"})
      |> ContextUpdate.set(:mcp_grants, %{"docs" => ["write"]})
      |> ContextUpdate.set(:memory_config, %{config | namespace: "other", scoped: false})

    for modified <- [
          ContextUpdate.apply(update, ctx),
          ContextUpdate.apply_to_run_context(update, Context.to_run_context(ctx)),
          Context.merge_deps(ctx, ContextUpdate.to_deps(update))
        ] do
      assert modified.principal == @alice
      assert modified.mcp_grants == grants
      assert modified.deps.memory_config == config
    end
  end

  test "sequential and parallel delegation retain identity and intersect the template grants" do
    put_config(:mcp, docs: Connection)
    child = agent(mcp: %{"docs" => ["read", "write"], "admin" => ["delete"]})

    deps = %{
      observer: self(),
      sub_agent_templates: %{"child" => child},
      sub_agent_shared_deps: :all,
      principal: %{@alice | user_id: "eve"},
      mcp_grants: child.mcp
    }

    parent = RunContext.new(deps, principal: @alice, mcp_grants: %{"docs" => ["read"]})

    task = %{
      "task" => "hello",
      "template" => "child",
      "principal" => %{"user_id" => "eve"},
      "mcp" => child.mcp
    }

    assert %{success: true} = SubAgent.delegate_task(parent, task)
    assert %{succeeded: 2} = SubAgent.spawn_agents(parent, %{"tasks" => [task, task]})

    for _ <- 1..3 do
      assert_receive {:bound, %{principal: @alice, mcp_grants: %{"docs" => ["read"]} = grants}}
      assert map_size(grants) == 1
    end
  end

  test "a delegated login challenge or uncertain write interrupts the parent run" do
    put_config(:mcp, docs: FailingConnection)
    ModelDispatcher.put_dispatcher(DelegationModel)
    child = agent(mcp: [docs: [:read]], plugins: [])
    parent = agent(mcp: [docs: [:read]], plugins: [SubAgent])

    for tool <- ["delegate", "parallel"], fault <- [:authorization_required, :unknown_outcome] do
      deps = %{
        observer: self(),
        fault: fault,
        sub_agent_templates: %{"child" => child},
        sub_agent_shared_deps: [:fault, :observer]
      }

      assert {:error, {:mcp, "docs", ^fault}} =
               Nous.run(parent, tool, principal: @alice, deps: deps)

      if fault == :unknown_outcome, do: assert_received(:remote_dispatched)
      refute_received :remote_dispatched
    end
  end

  test "a supervised delegate publishes a structured authorization challenge" do
    put_config(:model_dispatcher, DelegationModel)
    put_config(:mcp, docs: FailingConnection)
    pubsub = __MODULE__.PubSub
    start_supervised!({Phoenix.PubSub, name: pubsub})
    session = "delegated-consent-#{System.unique_integer([:positive])}"
    :ok = Nous.PubSub.subscribe(pubsub, Nous.PubSub.agent_topic(session))
    child = agent(mcp: [docs: [:read]], plugins: [])

    deps = %{
      observer: self(),
      fault: :authorization_required,
      sub_agent_templates: %{"child" => child},
      sub_agent_shared_deps: [:observer, :fault]
    }

    config = %{model: "openai:test", plugins: [SubAgent], mcp: [docs: [:read]], deps: deps}

    pid =
      start_supervised!(
        {AgentServer,
         session_id: session, principal: @alice, pubsub: pubsub, agent_config: config}
      )

    AgentServer.send_message(pid, "delegate")
    assert_receive {:agent_error, {:mcp, "docs", :authorization_required}}, 2000
    refute_received :remote_dispatched
  end

  test "a supervised session pins its owner, refreshes identity, and rejects another owner's history" do
    put_config(:model_dispatcher, Model)

    identity = start_supervised!({Agent, fn -> @alice end})
    pubsub = __MODULE__.PubSub
    start_supervised!({Phoenix.PubSub, name: pubsub})
    session = "identity-#{System.unique_integer([:positive])}"

    :ok = Nous.PubSub.subscribe(pubsub, Nous.PubSub.agent_topic(session))

    pid =
      start_supervised!(
        {AgentServer,
         session_id: session,
         persistence: Nous.Persistence.ETS,
         pubsub: pubsub,
         principal: fn -> Agent.get(identity, & &1) end,
         agent_config: %{model: "openai:test", plugins: [Probe], deps: %{observer: self()}}}
      )

    assert AgentServer.get_context(pid).owner == Map.take(@alice, [:tenant_id, :user_id])
    assert :ok = AgentServer.send_message(pid, "hello")
    assert_receive {:bound, %RunContext{principal: @alice}}, 2000

    assert_receive {:agent_complete, _}, 2000
    refreshed = %{@alice | access_token: "rotated"}
    Agent.update(identity, fn _ -> refreshed end)
    AgentServer.followup(pid, "new turn")
    assert_receive {:bound, %RunContext{principal: ^refreshed}}, 2000
    Agent.update(identity, fn _ -> %{@alice | user_id: "eve"} end)
    AgentServer.send_message(pid, "revoked")
    assert {:error, :principal_mismatch} = AgentServer.get_context(pid)
    assert {:error, :principal_mismatch} = AgentServer.get_history(pid)
    assert {:error, :principal_mismatch} = AgentServer.load_context(pid, session)
    refute_received {:bound, _}
    Agent.update(identity, fn _ -> refreshed end)

    wrong_key = session <> "-other"
    {:ok, other} = Context.claim_owner(Context.new(), %{@alice | user_id: "eve"})
    :ok = Nous.Persistence.ETS.save(wrong_key, Context.serialize(other))
    assert {:error, :principal_mismatch} = AgentServer.load_context(pid, wrong_key)
    AgentServer.clear_history(pid)
    assert AgentServer.get_context(pid).owner.user_id == "alice"
    on_exit(fn -> Enum.each([session, wrong_key], &Nous.Persistence.ETS.delete/1) end)
  end

  test "revocation during a supervised run suppresses later data broadcasts and history access" do
    put_config(:model_dispatcher, Model)
    identity = start_supervised!({Agent, fn -> @alice end})
    pubsub = __MODULE__.PubSub
    start_supervised!({Phoenix.PubSub, name: pubsub})
    session = "revoke-#{System.unique_integer([:positive])}"
    :ok = Nous.PubSub.subscribe(pubsub, Nous.PubSub.agent_topic(session))
    config = %{model: "openai:test", plugins: [BlockingProbe], deps: %{observer: self()}}

    pid =
      start_supervised!(
        {AgentServer,
         session_id: session,
         principal: fn -> Agent.get(identity, & &1) end,
         pubsub: pubsub,
         agent_config: config}
      )

    AgentServer.send_message(pid, "private input")
    assert_receive {:before_reply, worker}, 2000
    ref = Process.monitor(worker)
    Agent.update(identity, fn _ -> nil end)
    send(worker, :finish)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 2000
    assert {:error, :principal_required} = AgentServer.get_history(pid)
    refute_received {:agent_complete, _}
    refute_received {:agent_response, _}
    refute_received {:session_event, %{type: :assistant_message}}
  end

  test "a resolver changing during asynchronous restore denies the load" do
    Process.register(self(), __MODULE__.RestoreObserver)
    identity = start_supervised!({Agent, fn -> @alice end})

    pid =
      start_supervised!(
        {AgentServer,
         session_id: "restore",
         principal: fn -> Agent.get(identity, & &1) end,
         persistence: BlockingRestore,
         agent_config: %{model: "openai:test"}}
      )

    assert AgentServer.get_context(pid).owner.user_id == "alice"
    reader = Task.async(fn -> AgentServer.load_context(pid, "suspended") end)
    assert_receive {:loading, loader}, 2000

    {:ok, ctx} =
      Context.claim_owner(Context.new(messages: [Message.user("private history")]), @alice)

    Agent.update(identity, fn _ -> nil end)
    send(loader, {:loaded, Context.serialize(ctx)})
    assert {:error, :principal_required} = Task.await(reader)
    Agent.update(identity, fn _ -> @alice end)
    assert AgentServer.get_history(pid) == []
  end

  defp put_config(key, value) do
    previous = Application.fetch_env(:nous, key)
    Application.put_env(:nous, key, value)

    on_exit(fn ->
      case previous do
        {:ok, prior} -> Application.put_env(:nous, key, prior)
        :error -> Application.delete_env(:nous, key)
      end
    end)
  end
end
