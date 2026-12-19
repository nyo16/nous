defmodule Nous.EventSink.PubSub do
  @moduledoc """
  Publishes JSON events to Google Cloud Pub/Sub with
  [PubsubGrpc](https://hex.pm/packages/pubsub_grpc).

  Add `{:pubsub_grpc, "~> 0.8.4"}` to the host application and configure its
  credentials there. Supply `:project_id` and the short `:topic` ID. Optional
  `:timeout` is the gRPC deadline in milliseconds (default 5,000).

  The `name` message attribute mirrors the envelope's dotted event name for
  subscription filters. A successful publish requires a server message ID.
  """
  @behaviour Nous.EventSink

  @impl true
  def init(opts) do
    project = opts[:project_id]
    topic = opts[:topic]
    timeout = Keyword.get(opts, :timeout, 5_000)

    cond do
      Keyword.keys(opts) -- [:project_id, :topic, :timeout] != [] ->
        {:error, :invalid_options}

      not valid_project?(project) ->
        {:error, :invalid_project_id}

      not valid_topic?(topic) ->
        {:error, :invalid_topic}

      not (is_integer(timeout) and timeout > 0) ->
        {:error, :invalid_timeout}

      not Code.ensure_loaded?(PubsubGrpc) or
          not function_exported?(PubsubGrpc, :publish_message, 5) ->
        {:error, :pubsub_grpc_not_loaded}

      true ->
        {:ok, {project, topic, timeout}}
    end
  end

  # Project numbers and legacy domain-scoped IDs are also accepted by the client.
  defp valid_project?(id) when is_binary(id) do
    id =~ ~r/\A[a-z][a-z0-9-]{4,28}[a-z0-9]\z/ or
      id =~ ~r/\A[0-9]{1,19}\z/ or
      id =~ ~r/\A[a-z0-9.-]+\.[a-z0-9-]+:[a-z][a-z0-9-]*[a-z0-9]\z/
  end

  defp valid_project?(_), do: false

  defp valid_topic?(topic) do
    is_binary(topic) and topic =~ ~r/\A[a-zA-Z][a-zA-Z0-9._~+%-]{2,254}\z/ and
      not String.starts_with?(topic, "goog")
  end

  @impl true
  def publish(event, {project, topic, timeout}) do
    attributes = %{"name" => event.name}
    args = [project, topic, JSON.encode!(event), attributes, [timeout: timeout]]

    case apply(PubsubGrpc, :publish_message, args) do
      {:ok, %{message_ids: [id]}} when is_binary(id) and byte_size(id) > 0 -> :ok
      {:ok, _} -> {:error, :unacknowledged}
      {:error, _} -> {:error, :publish_failed}
    end
  end
end
