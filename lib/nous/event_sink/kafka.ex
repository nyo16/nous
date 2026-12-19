defmodule Nous.EventSink.Kafka do
  @moduledoc """
  Publishes JSON events to Kafka through an application-owned `:brod` client.

  Configure `:client` with the registered client name and `:topic` with a Kafka
  topic string. Start the client with `auto_start_producers: true` or start the
  topic producer yourself. Keep producer acknowledgements enabled: a record
  without a broker-assigned offset counts as a failed delivery.

  Records are partitioned by the hash of the trace ID, or the event name when
  there is no trace ID. Broker endpoints and credentials belong on the client.
  """

  @behaviour Nous.EventSink

  @impl true
  def init(client: client, topic: topic), do: configure(client, topic)
  def init(topic: topic, client: client), do: configure(client, topic)
  def init(_opts), do: {:error, :invalid_options}

  defp configure(client, topic) do
    cond do
      not is_atom(client) or client in [nil, true, false, :undefined, :""] ->
        {:error, :invalid_client}

      not valid_topic?(topic) ->
        {:error, :invalid_topic}

      not Code.ensure_loaded?(:brod) ->
        {:error, :brod_not_loaded}

      true ->
        {:ok, {client, topic}}
    end
  end

  defp valid_topic?(topic) do
    is_binary(topic) and byte_size(topic) in 1..249 and topic not in [".", ".."] and
      Regex.match?(~r/\A[A-Za-z0-9._-]+\z/, topic)
  end

  @impl true
  def publish(event, {client, topic}) do
    produce(client, topic, key(event), JSON.encode!(event))
  rescue
    _error in [ErlangError, Protocol.UndefinedError] -> {:error, :invalid_event}
  end

  defp key(%{metadata: %{trace_id: id}}) when is_binary(id) and id != "", do: id
  defp key(event), do: event.name

  defp produce(client, topic, key, value) do
    case apply(:brod, :produce_sync_offset, [client, topic, :hash, key, value]) do
      {:ok, offset} when is_integer(offset) and offset >= 0 -> :ok
      {:ok, _unknown_offset} -> {:error, :unacknowledged}
      {:error, :client_down} -> {:error, :client_unavailable}
      {:error, _reason} -> {:error, :publish_failed}
    end
  catch
    :error, _reason -> {:error, :publish_failed}
    :exit, _reason -> {:error, :publish_failed}
  end
end
