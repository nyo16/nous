defmodule Nous.EventSink.KafkaTest do
  use ExUnit.Case, async: true

  alias Nous.EventSink.Kafka

  @topic "nous.events"
  @event %{
    version: 1,
    name: "nous.agent.run.start",
    timestamp_us: 1_750_000_000_000_000,
    metadata: %{trace_id: "trace-1"},
    measurements: %{}
  }

  test "only a single client name and topic are accepted" do
    for opts <- [
          [],
          [client: :client],
          [topic: @topic],
          [client: :client, topic: @topic, topic: "other"],
          [client: :client, topic: @topic, sasl: {:plain, "user", "private"}]
        ] do
      assert {:error, :invalid_options} = Kafka.init(opts)
    end

    for client <- [nil, false, true, :undefined, "client", self()] do
      assert {:error, :invalid_client} = Kafka.init(client: client, topic: @topic)
    end
  end

  test "rejects invalid Kafka topics, including reserved names and oversized topics" do
    for topic <- [nil, :topic, "", ".", "..", "a/b", "a\n", <<255>>, String.duplicate("a", 250)] do
      assert {:error, :invalid_topic} = Kafka.init(topic: topic, client: :client)
    end

    assert {:ok, _} = Kafka.init(topic: String.duplicate("a", 249), client: :client)
  end

  test "initialization can precede the client, but publishing cannot report success" do
    assert {:ok, state} = Kafka.init(client: :nous_absent_kafka_client, topic: @topic)
    event = Map.put(@event, :message, "private")
    assert {:error, :client_unavailable} = Kafka.publish(event, state)
  end

  test "encoding failures do not expose the message" do
    assert {:ok, state} = Kafka.init(client: :nous_absent_kafka_client, topic: @topic)
    event = Map.put(@event, :message, <<"private", 255>>)
    assert {:error, :invalid_event} = Kafka.publish(event, state)
  end

  if System.get_env("NOUS_KAFKA_INTEGRATION") == "1" do
    @endpoints [{"127.0.0.1", 19_092}]

    test "Kafka stores keyed JSON envelopes and only acknowledged writes count as deliveries" do
      state = start_sink(__MODULE__, -1)

      expected = %{
        "version" => 1,
        "name" => @event.name,
        "timestamp_us" => @event.timestamp_us,
        "metadata" => %{},
        "measurements" => %{}
      }

      assert round_trip(state, %{@event | metadata: %{}}, @event.name) == expected

      traced = %{"metadata" => %{"trace_id" => "trace-1"}, "message" => "hello"}

      assert round_trip(state, Map.put(@event, :message, "hello"), "trace-1") ==
               Map.merge(expected, traced)

      unacknowledged = start_sink(:nous_kafka_no_acks, 0)
      assert {:error, :unacknowledged} = Kafka.publish(@event, unacknowledged)
    end

    defp round_trip(state, event, key) do
      assert {:ok, offset} = :brod.resolve_offset(@endpoints, @topic, 0)
      assert :ok = Kafka.publish(event, state)

      assert {:ok, {_, [{:kafka_message, ^offset, ^key, value, _, _, _} | _]}} =
               :brod.fetch(@endpoints, @topic, 0, offset)

      JSON.decode!(value)
    end

    defp start_sink(client, required_acks) do
      assert {:ok, state} = Kafka.init(client: client, topic: @topic)

      assert :ok =
               :brod.start_client(@endpoints, client,
                 auto_start_producers: true,
                 default_producer_config: [required_acks: required_acks]
               )

      on_exit(fn -> :brod.stop_client(client) end)
      state
    end
  end
end
