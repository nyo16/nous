defmodule Nous.EventSink.PubSub do
  @moduledoc """
  Broadcasts `{:nous_event, envelope}` to a Phoenix.PubSub topic.

  Supply `:topic` and `:pubsub` (defaults to the server configured with
  `config :nous, pubsub: MyApp.PubSub`). The host application supervises
  the server. A successful broadcast does not acknowledge subscribers.
  """
  @behaviour Nous.EventSink

  @impl true
  def init(opts) do
    server = Keyword.get_lazy(opts, :pubsub, &Nous.PubSub.configured_pubsub/0)
    topic = opts[:topic]

    cond do
      Keyword.keys(opts) -- [:topic, :pubsub] != [] -> {:error, :invalid_options}
      not is_atom(server) or server in [nil, false, true] -> {:error, :invalid_pubsub}
      not is_binary(topic) or topic == "" or not String.valid?(topic) -> {:error, :invalid_topic}
      not Nous.PubSub.available?(server) -> {:error, :phoenix_pubsub_not_loaded}
      true -> {:ok, {server, topic}}
    end
  end

  @impl true
  def publish(event, {server, topic}) do
    # Unlike the optional UI notifications, a missing server is a failed delivery.
    apply(Phoenix.PubSub, :broadcast, [server, topic, {:nous_event, event}])
  rescue
    _ in [ArgumentError, MatchError] -> {:error, :pubsub_unavailable}
  end
end
