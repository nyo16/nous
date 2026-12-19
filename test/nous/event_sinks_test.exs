defmodule Nous.EventSinksTest do
  use ExUnit.Case, async: false

  alias Nous.Agent.Context
  alias Nous.EventSink.{Kafka, PubSub}
  alias Nous.Test.ScriptedDispatcher
  alias Nous.{EventSinks, Message}

  @moduletag :capture_log

  defmodule Mailbox do
    @behaviour Nous.EventSink

    @impl true
    def init(opts),
      do: {:ok, {Keyword.fetch!(opts, :receiver), Keyword.get(opts, :tag, :mailbox)}}

    @impl true
    def publish(event, {receiver, tag}) do
      send(receiver, {tag, event})
      :ok
    end
  end

  setup do
    previous = Application.fetch_env(:nous, :event_sinks)

    on_exit(fn ->
      case previous do
        :error -> Application.delete_env(:nous, :event_sinks)
        {:ok, config} -> Application.put_env(:nous, :event_sinks, config)
      end
    end)

    :ok
  end

  defp live, do: [adapter: Mailbox, receiver: self(), tag: :nous_event]

  defp start(config) do
    Application.put_env(:nous, :event_sinks, config)
    start_supervised!(EventSinks)
  end

  defp received(tag, events \\ []) do
    receive do
      {^tag, envelope} -> received(tag, [envelope | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  test "sinks receive every core and Eval event, including those outside runs" do
    start(live: live())
    events = Nous.Eval.Telemetry.all_events()

    for name <- events do
      :telemetry.execute(name, %{count: 3, input: "private"}, %{
        session_id: "private",
        response: %{content: "private"},
        arguments: "private",
        reason: "private"
      })
    end

    assert %{live: %{failed: 0, dropped: 0}} = EventSinks.flush(:infinity)
    delivered = received(:nous_event)
    assert Enum.map(delivered, & &1.name) == Enum.map(events, &Enum.join(&1, "."))
    refute JSON.encode!(delivered) =~ "private"
  end

  test "all live session types have a sequence, not their raw log records" do
    start(live: live())

    ctx =
      Context.new()
      |> Context.add_messages([
        Message.system("private instructions"),
        Message.user("private prompt"),
        Message.assistant("private output"),
        Message.tool("call-1", "private tool result")
      ])

    for type <- Nous.Session.Event.types(), not Nous.Session.Event.surface?(type), reduce: ctx do
      acc -> Context.log_event(acc, type, %{raw: "private"})
    end

    assert %{live: %{failed: 0, dropped: 0}} = EventSinks.flush()
    events = received(:nous_event)

    assert Enum.map(events, & &1.name) ==
             Enum.map(Nous.Session.Event.types(), &"nous.session.#{&1}")

    assert Enum.map(events, & &1.measurements.seq) == Enum.to_list(0..(length(events) - 1))
    refute JSON.encode!(events) =~ "private"
  end

  test "message permission is per sink, opt-in, and never exports history or raw telemetry" do
    start(live: [include_messages: true] ++ live(), archive: [adapter: Mailbox, receiver: self()])
    ScriptedDispatcher.install(["private answer", "second answer"])
    agent = Nous.new("openai:gpt-4o-mini", name: "helper")

    assert {:ok, first} =
             Nous.run(agent, "private prompt",
               message_history: [Message.user("old secret"), Message.assistant("old secret")],
               deps: %{session_id: "private session"}
             )

    assert {:ok, second} = Nous.run(agent, "second question", context: first.context)
    assert {:ok, _} = Context.deserialize(Context.serialize(second.context))
    assert %{live: %{failed: 0}, archive: %{failed: 0}} = EventSinks.flush()
    live = received(:nous_event)
    archive = received(:mailbox)
    assert Enum.map(live, & &1.name) == Enum.map(archive, & &1.name)
    refute Enum.any?(archive, &Map.has_key?(&1, :message))
    refute JSON.encode!(archive) =~ "private"
    refute JSON.encode!(live) =~ "old secret"
    refute JSON.encode!(live) =~ "private session"

    assert [prompt, answer, next, reply] = Enum.filter(live, &Map.has_key?(&1, :message))
    assert prompt.message == "private prompt"
    assert answer.message == "private answer"
    assert next.message == "second question"
    assert reply.message == "second answer"
    assert prompt.metadata.trace_id == first.context.run.trace_id
    assert next.metadata.trace_id == second.context.run.trace_id
    assert reply.metadata.agent_run_id == second.context.run.agent_run_id
  end

  test "even opted-in sinks never receive system, tool, multipart, reasoning or oversized content" do
    start(live: [include_messages: true] ++ live())

    Context.add_messages(Context.new(), [
      Message.system("private"),
      Message.user("private image URL", metadata: %{content_parts: []}),
      Message.user("private image URL", metadata: %{"content_parts" => []}),
      Message.assistant("private tool call",
        tool_calls: [%{id: "id", name: "probe", arguments: %{}}]
      ),
      Message.tool("id", "private tool result"),
      Message.assistant("visible", reasoning_content: "private thought"),
      Message.user(String.duplicate("x", 16_384)),
      Message.user(String.duplicate("y", 16_385))
    ])

    assert %{live: %{sent: 8}} = EventSinks.flush()
    events = received(:nous_event)
    assert ["visible", boundary] = for(%{message: text} <- events, do: text)
    assert byte_size(boundary) == 16_384
    refute JSON.encode!(events) =~ "private"
  end

  test "Google Pub/Sub rejects invalid IDs, deadlines and Phoenix configuration" do
    for opts <- [
          [project_id: "my-project", topic: "googReserved"],
          [project_id: "my-project", topic: "projects/my-project/topics/events"],
          [project_id: "bad project", topic: "events"],
          [project_id: "my-project", topic: "events", timeout: 0],
          [pubsub: __MODULE__, topic: "events"]
        ] do
      assert {:error, reason} = PubSub.init(opts)
      assert reason in [:invalid_options, :invalid_project_id, :invalid_topic, :invalid_timeout]
    end
  end

  unless Code.ensure_loaded?(PubsubGrpc) do
    test "a configured Google sink fails explicitly without the host gRPC client" do
      assert {:error, :pubsub_grpc_not_loaded} =
               PubSub.init(project_id: "my-project", topic: "nous.events")
    end
  end

  test "invalid or duplicate privacy options fail before any destination starts" do
    for config <- [
          [live: [include_messages: "false"] ++ live()],
          [live: [include_messages: true, include_messages: false] ++ live()],
          [live: live(), live: live()],
          [live: live(), bad: [adapter: PubSub, project_id: "my-project", topic: ""]],
          [live: [max_pending: 0] ++ live()],
          [bad: [adapter: String]]
        ] do
      Application.put_env(:nous, :event_sinks, config)
      assert_raise ArgumentError, fn -> EventSinks.start_link([]) end
      assert {:error, :disabled} = EventSinks.flush()
    end
  end

  test "a missing broker and a saturated adapter do not stall other subscribers" do
    sup =
      start(
        archive: [adapter: Kafka, client: :missing_sink_client, topic: "nous.events"],
        live: live(),
        slow: [adapter: Mailbox, receiver: self(), max_pending: 1]
      )

    {:slow, slow, _, _} = List.keyfind(Supervisor.which_children(sup), :slow, 0)
    :sys.suspend(slow)

    try do
      Context.add_messages(Context.new(), [Message.user("one"), Message.assistant("two")])
      assert_receive {:nous_event, %{name: "nous.session.user_message"}}, 1000
      assert_receive {:nous_event, %{name: "nous.session.assistant_message"}}, 1000
      assert {:error, :timeout} = EventSinks.flush(1)
    after
      :sys.resume(slow)
    end

    assert %{
             live: %{sent: 2, dropped: 0},
             slow: %{sent: 1, dropped: 1},
             archive: %{sent: 0, failed: 2}
           } = EventSinks.flush()

    assert_received {:mailbox, %{name: "nous.session.user_message"}}
  end

  if System.get_env("NOUS_KAFKA_INTEGRATION") == "1" do
    test "real Kafka defaults to metadata even alongside a sink with messages enabled" do
      endpoints = [{"127.0.0.1", 19_092}]
      topic = "nous.events"
      client = :nous_sink_integration
      :ok = :brod.start_client(endpoints, client, auto_start_producers: true)
      on_exit(fn -> :brod.stop_client(client) end)

      start(
        archive: [adapter: Kafka, client: client, topic: topic],
        live: [include_messages: true] ++ live()
      )

      assert {:ok, offset} = :brod.resolve_offset(endpoints, topic, 0)

      Nous.Telemetry.RunScope.with_scope(%{trace_id: "trace-a"}, fn ->
        Context.add_message(Context.new(), Message.user("private text"))
        :telemetry.execute([:nous, :agent, :run, :stop], %{duration: 41}, %{trace_id: "trace-a"})
      end)

      assert %{archive: %{sent: 2, failed: 0}, live: %{sent: 2}} = EventSinks.flush()

      assert [%{message: "private text"}, %{measurements: %{duration: 41}}] =
               received(:nous_event)

      assert {:ok, {_, records}} = :brod.fetch(endpoints, topic, 0, offset)

      assert [
               {:kafka_message, ^offset, "trace-a", first, _, _, _},
               {:kafka_message, _, "trace-a", second, _, _, _}
             ] = records

      assert %{"name" => "nous.session.user_message"} = JSON.decode!(first)
      refute first =~ "private text"

      assert %{"name" => "nous.agent.run.stop", "measurements" => %{"duration" => 41}} =
               JSON.decode!(second)
    end
  end

  test "replacing a sink does not duplicate telemetry or forward to a previous worker" do
    sup = start(live: live())
    :ok = Supervisor.terminate_child(sup, :live)
    {:ok, _} = Supervisor.restart_child(sup, :live)
    :telemetry.execute([:nous, :tool, :timeout], %{timeout: 123}, %{tool_name: "probe"})
    Context.log_event(Context.new(), :turn_end)
    assert %{live: %{sent: 2}} = EventSinks.flush()

    assert [%{measurements: %{timeout: 123}}, %{name: "nous.session.turn_end"}] =
             received(:nous_event)

    stop_supervised!(EventSinks)
    assert {:error, :disabled} = EventSinks.flush()
  end
end
