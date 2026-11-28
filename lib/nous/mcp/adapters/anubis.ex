defmodule Nous.MCP.Adapters.Anubis do
  @moduledoc """
  MCP adapter for a host-supervised `Anubis.Client` from the optional
  `{:anubis_mcp, "~> 2.2.0"}` package.

  Return `{:ok, {Nous.MCP.Adapters.Anubis, client_name}}` from your
  connection after the client's handshake succeeds. Both HTTP and stdio
  clients use this handle. An HTTP consent challenge returns
  `:authorization_required`; the host initiates its authorization flow.
  Only the MCP result's `content` and `structuredContent` reach the agent.
  """

  @behaviour Nous.MCP.Adapter

  alias Anubis.Client

  @compile {:no_warn_undefined, Client}

  @impl true
  def list_tools(client, cursor) do
    opts = if is_nil(cursor), do: [], else: [cursor: cursor]

    with :ok <- available?() do
      case Client.list_tools(client, opts) do
        {:ok, %{is_error: false, result: %{"tools" => tools} = result}} when is_list(tools) ->
          {:ok, tools, result["nextCursor"]}

        {:error, error} ->
          {:error, classify(error, :unavailable)}

        _ ->
          {:error, :unavailable}
      end
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @impl true
  def call_tool(client, name, arguments) do
    with :ok <- available?() do
      case Client.call_tool(client, name, arguments) do
        {:ok, %{is_error: false, result: result}} when is_map(result) ->
          {:ok, Map.take(result, ["content", "structuredContent"])}

        {:ok, %{is_error: true}} ->
          {:error, :remote_error}

        {:error, error} ->
          {:error, classify(error, :unknown_outcome)}

        _ ->
          {:error, :unknown_outcome}
      end
    end
  catch
    :exit, {:noproc, _} -> {:error, :unavailable}
    :exit, _ -> {:error, :unknown_outcome}
  end

  defp available? do
    if Code.ensure_loaded?(Client), do: :ok, else: {:error, :unavailable}
  end

  defp classify(%{data: %{original_reason: {:authorization_required, _}}}, _),
    do: :authorization_required

  defp classify(%{data: %{original_reason: {:http_error, 401, _}}}, _), do: :unauthenticated
  defp classify(%{data: %{original_reason: {:http_error, 403, _}}}, _), do: :forbidden
  defp classify(%{data: %{original_reason: :session_expired}}, _), do: :unavailable

  defp classify(%{reason: reason}, fallback)
       when reason in [:send_failure, :request_timeout, :request_cancelled, :client_terminated],
       do: fallback

  defp classify(%{code: code}, _) when is_integer(code), do: :remote_error
  defp classify(_, fallback), do: fallback
end
