defmodule Nous.EventSink do
  @moduledoc """
  Adapter for the Nous event stream. Configure one or more named sinks in
  `config/runtime.exs`. No sink runs by default.

      config :nous, :event_sinks,
        archive: [adapter: Nous.EventSink.Kafka, client: :kafka_client, topic: "nous.events"],
        cloud: [adapter: Nous.EventSink.PubSub, project_id: "my-project", topic: "nous.events"]

  Each sink has a dedicated ordered worker. `:max_pending` (default 256)
  includes the in-flight event. A full queue drops new events for that sink
  only. Nous does not retry or persist events. See `Nous.EventSinks.flush/1`.

  Set `include_messages: true` only on destinations authorized to receive
  user and assistant text. The default is `false`. This applies to new
  session appends, not telemetry payloads or the separate session PubSub
  interface. See the [observability guide](observability.html#event-sinks).
  """

  @typedoc """
  Versioned envelope shared by all adapters. `timestamp_us` is Unix time.
  `name` joins the telemetry atoms with dots, e.g. `nous.agent.run.start`.
  Live session appends use `nous.session.` followed by the log event type.
  """
  @type event :: %{
          optional(:message) => String.t(),
          version: 1,
          name: String.t(),
          timestamp_us: integer(),
          measurements: %{optional(atom()) => number()},
          metadata: %{optional(atom()) => String.t() | number() | boolean()}
        }

  @doc "Validate adapter options at startup. Return the private state passed to `publish/2`."
  @callback init(keyword()) :: {:ok, term()} | {:error, atom()}

  @doc """
  Deliver one event from the sink worker. Use finite timeouts. Return `:ok`
  only on success. Do not log events or emit Nous events from this callback.
  """
  @callback publish(event(), term()) :: :ok | {:error, term()}
end
