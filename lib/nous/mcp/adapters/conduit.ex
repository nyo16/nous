defmodule Nous.MCP.Adapters.Conduit do
  @moduledoc """
  Connects Nous tools to a host-supervised `ConduitMcp.Client`.

  Add `{:conduit_mcp, "~> 0.11.6"}` to the host application. Return
  `{:ok, {Nous.MCP.Adapters.Conduit, client_name}}` from `c:Nous.MCP.Connection.connect/1`
  using the client's configured `:name`, not its supervisor PID.

  Conduit policies, hooks and policy telemetry receive the run's `tenant_id`
  and `user_id`, not additional principal fields. Use opaque IDs. Runs without
  a principal share the service client's approvals. Resolve separate clients
  for different transport credentials; a policy identity does not select tokens.
  """

  @behaviour Nous.MCP.Adapter

  alias ConduitMcp.Client

  @compile {:no_warn_undefined, Client}

  @impl true
  def bind(client, %{principal: owner, tools: names}) do
    if Code.ensure_loaded?(Client) do
      {:ok, {client, owner, names}}
    else
      {:error, :unavailable}
    end
  end

  @impl true
  def list_tools({client, owner, names}, cursor) do
    case Client.list_tools(client, principal: owner, require_unique: names, cursor: cursor) do
      {:ok, %{tools: tools, next_cursor: next}} ->
        {:ok, Enum.map(tools, & &1.raw), next}

      {:error, %{kind: :protocol, reason: {:duplicate_tool, name}}} ->
        {:error, {:duplicate_tool, name}}

      {:error, error} ->
        classify(error, :unavailable)
    end
  end

  @impl true
  def call_tool({client, owner, _names}, name, arguments) do
    case Client.call_tool(client, name, arguments, principal: owner) do
      {:ok, %{withheld: true}} -> {:error, :unknown_outcome}
      {:ok, %{is_error: true}} -> {:error, :remote_error}
      {:ok, result} -> model_result(result)
      {:error, %{phase: :task_result}} -> {:error, :unknown_outcome}
      {:error, error} -> classify(error, :unknown_outcome)
    end
  end

  defp model_result(%{content: content, structured: structured}) do
    with {:ok, blocks} <- project_blocks(content, []) do
      data = %{"content" => blocks}

      if is_nil(structured),
        do: {:ok, data},
        else: {:ok, Map.put(data, "structuredContent", structured)}
    end
  end

  # Protocol metadata belongs to the host. Structured content, in contrast,
  # is application data and may legitimately have a field named `_meta`.
  defp project_blocks([], acc), do: {:ok, Enum.reverse(acc)}

  defp project_blocks([block | rest], acc) do
    case project_block(block) do
      :invalid -> {:error, :unknown_outcome}
      projected -> project_blocks(rest, [projected | acc])
    end
  end

  defp project_block(%{"type" => "text", "text" => text}) when is_binary(text),
    do: %{"type" => "text", "text" => text}

  defp project_block(%{"type" => type, "data" => data, "mimeType" => mime})
       when type in ["image", "audio"] and is_binary(data) and is_binary(mime),
       do: %{"type" => type, "data" => data, "mimeType" => mime}

  defp project_block(%{"type" => "resource_link", "uri" => uri, "name" => name} = link)
       when is_binary(uri) and is_binary(name),
       do: Map.take(link, ~w(type uri name title description mimeType size))

  defp project_block(%{"type" => "resource", "resource" => %{"uri" => uri} = resource})
       when is_binary(uri) do
    case resource do
      %{"text" => text} when is_binary(text) -> embedded(resource, "text")
      %{"blob" => blob} when is_binary(blob) -> embedded(resource, "blob")
      _ -> :invalid
    end
  end

  defp project_block(_), do: :invalid

  defp embedded(resource, field),
    do: %{"type" => "resource", "resource" => Map.take(resource, ["uri", "mimeType", field])}

  defp classify(%{kind: :closed, data: %{kind: :auth} = cause}, fallback),
    do: classify(cause, fallback)

  defp classify(%{kind: :auth, reason: reason}, _fallback)
       when reason in [:forbidden, :insufficient_scope, {:http_status, 403}],
       do: {:error, :forbidden}

  defp classify(%{kind: :auth}, _fallback), do: {:error, :authorization_required}
  defp classify(%{kind: :denied}, _fallback), do: {:error, :forbidden}

  defp classify(%{kind: kind}, _fallback)
       when kind in [:unavailable, :overloaded, :session_expired, :rate_limited],
       do: {:error, :unavailable}

  defp classify(%{kind: :not_found}, _fallback), do: {:error, :remote_error}
  defp classify(%{kind: :protocol, reason: {:jsonrpc, _}}, _fallback), do: {:error, :remote_error}

  # A broken response does not establish that a dispatched tool failed.
  defp classify(_error, fallback), do: {:error, fallback}
end
