defmodule Nous.MCP.Adapters.Conduit do
  @moduledoc """
  Connects Nous tools to a host-supervised `ConduitMcp.Client`.

  Add `{:conduit_mcp, "~> 0.11.5"}` to the host application. Return
  `{:ok, {Nous.MCP.Adapters.Conduit, client_name}}` from `c:Nous.MCP.Connection.connect/1`
  using the client's configured `:name`, not its supervisor PID. For user-scoped
  credentials, resolve a separate client for the authenticated tenant and user.
  """

  @behaviour Nous.MCP.Adapter

  alias ConduitMcp.Client

  @compile {:no_warn_undefined, Client}

  @impl true
  def list_tools(client, cursor) do
    if Code.ensure_loaded?(Client) do
      opts = if is_nil(cursor), do: [], else: [cursor: cursor]

      case Client.list_tools(client, opts) do
        {:ok, %{tools: tools, next_cursor: next}} ->
          {:ok, Enum.map(tools, & &1.raw), next}

        {:error, error} ->
          classify(error, :unavailable)
      end
    else
      {:error, :unavailable}
    end
  end

  @impl true
  def call_tool(client, name, arguments) do
    if Code.ensure_loaded?(Client) do
      case Client.call_tool(client, name, arguments) do
        {:ok, %{is_error: true}} ->
          {:error, :remote_error}

        {:ok, %{content: content, structured: nil}} ->
          {:ok, %{"content" => content}}

        {:ok, %{content: content, structured: structured}} ->
          {:ok, %{"content" => content, "structuredContent" => structured}}

        {:error, error} ->
          classify(error, :unknown_outcome)
      end
    else
      {:error, :unavailable}
    end
  end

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
