# Run with `elixir integration/pubsub_grpc.exs` on Elixir 1.19+/OTP 28+
# against a disposable Google Cloud Pub/Sub emulator at 127.0.0.1:8085.
Mix.install(
  [{:nous, path: Path.expand("..", __DIR__)}, {:pubsub_grpc, "~> 0.8.4"}],
  config: [pubsub_grpc: [emulator: [host: "127.0.0.1", port: 8085]]]
)

ExUnit.start()

defmodule Nous.PubSubIntegrationTest do
  use ExUnit.Case, async: false

  alias Nous.Agent.Context
  alias Nous.EventSink.PubSub
  alias Nous.EventSinks

  @project "nous-local"

  test "gRPC publishes filterable JSON, respects per-topic privacy and counts rejected messages" do
    suffix = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    public = topic("metadata-" <> suffix)
    private = topic("content-" <> suffix)

    Application.put_env(:nous, :event_sinks,
      metadata: [adapter: PubSub, project_id: @project, topic: public],
      content: [adapter: PubSub, project_id: @project, topic: private, include_messages: true],
      missing: [adapter: PubSub, project_id: @project, topic: "missing-" <> suffix]
    )

    on_exit(fn -> Application.delete_env(:nous, :event_sinks) end)
    start_supervised!(EventSinks)

    :telemetry.execute([:nous, :agent, :run, :start], %{}, %{
      trace_id: "trace-1",
      prompt: "hidden"
    })

    Context.add_message(Context.new(), Nous.Message.user("permitted text"))

    assert %{
             metadata: %{sent: 2, failed: 0},
             content: %{sent: 2, failed: 0},
             missing: %{sent: 0, failed: 2}
           } = EventSinks.flush(15_000)

    Enum.each([public, private], fn topic ->
      events = pull(topic, 2, %{})
      assert %{"metadata" => %{"trace_id" => "trace-1"}} = events["nous.agent.run.start"]
      assert %{"measurements" => %{"seq" => 0}} = message = events["nous.session.user_message"]

      if topic == private do
        assert message["message"] == "permitted text"
      else
        refute Map.has_key?(message, "message")
      end
    end)
  end

  defp topic(id) do
    assert {:ok, _} = PubsubGrpc.create_topic(@project, id)
    on_exit(fn -> PubsubGrpc.delete_topic(@project, id) end)
    assert {:ok, _} = PubsubGrpc.create_subscription(@project, id, id)
    on_exit(fn -> PubsubGrpc.delete_subscription(@project, id) end)
    id
  end

  defp pull(_, 0, events), do: events

  defp pull(subscription, count, events) do
    assert {:ok, [_ | _] = deliveries} =
             PubsubGrpc.pull(@project, subscription, count, timeout: 5_000)

    events =
      Enum.reduce(deliveries, events, fn %{message: message}, acc ->
        assert %{"name" => name} = message.attributes
        refute message.data =~ "hidden"
        assert %{"name" => ^name, "version" => 1} = event = JSON.decode!(message.data)
        Map.put(acc, name, event)
      end)

    :ok = PubsubGrpc.acknowledge(@project, subscription, Enum.map(deliveries, & &1.ack_id))
    pull(subscription, count - length(deliveries), events)
  end
end
