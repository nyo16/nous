defmodule Nous.MCPConduitTransportTest do
  use ExUnit.Case, async: false

  alias ConduitMcp.Client
  alias Nous.{MCP, RunContext, ToolExecutor}
  alias Nous.MCP.Adapters.Conduit

  @moduletag :capture_log
  @selection %{"docs" => ["write"]}
  @legacy "2025-11-25"
  @write %{
    "name" => "write",
    "description" => "Create a document",
    "inputSchema" => %{"type" => "object"}
  }

  @behaviour MCP.Connection
  @impl true
  def connect(ctx), do: {:ok, {Conduit, ctx.deps.client}}

  setup do
    before = Application.fetch_env(:nous, :mcp)
    Application.put_env(:nous, :mcp, docs: __MODULE__)

    on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:nous, :mcp, value)
        :error -> Application.delete_env(:nous, :mcp)
      end
    end)
  end

  test "discovery distinguishes authorization failures on the initial probe before readiness" do
    for {status, reason} <- [{401, :authorization_required}, {403, :forbidden}] do
      ctx = context(:auto, fn "server/discover", _ -> status end)
      assert {:error, {:mcp, "docs", ^reason}} = MCP.tools(@selection, ctx)
    end
  end

  test "discovery rejects conflicting selected tools on one page or across pages" do
    other = %{@write | "description" => "Overwrite a document"}

    for pages <- [
          %{nil => %{"tools" => [@write, other]}},
          %{
            nil => %{"tools" => [@write], "nextCursor" => "second"},
            "second" => %{"tools" => [other]}
          }
        ] do
      ctx =
        context(@legacy, fn "tools/list", params ->
          %{"result" => Map.fetch!(pages, params["cursor"])}
        end)

      assert {:error, {:mcp, "docs", {:duplicate_tool, "write"}}} = MCP.tools(@selection, ctx)
    end
  end

  test "losing a completed legacy task result leaves the write outcome unknown without replay" do
    owner = self()
    write = Map.put(@write, "execution", %{"taskSupport" => "required"})

    task = %{
      "taskId" => "write-1",
      "status" => "completed",
      "createdAt" => "2025-11-25T10:30:00Z",
      "lastUpdatedAt" => "2025-11-25T10:30:01Z",
      "ttl" => 60_000
    }

    for failure <- [429, %{"error" => %{"code" => -32603, "message" => "Result unavailable"}}] do
      ctx =
        context(@legacy, fn
          "tools/list", _ ->
            %{"result" => %{"tools" => [write]}}

          "tools/call", params ->
            send(owner, {:call, params})
            %{"result" => %{"task" => task}}

          "tasks/result", params ->
            send(owner, {:result, params})
            failure
        end)

      assert {:ok, [tool]} = MCP.tools(@selection, ctx)
      assert {:error, {:mcp, "docs", :unknown_outcome}} = ToolExecutor.execute(tool, %{}, ctx)
      assert_received {:call, %{"name" => "write", "task" => %{}}}
      assert_received {:result, %{"taskId" => "write-1"}}
      refute_received {:call, _}
    end
  end

  test "malformed content after a write interrupts the call instead of publishing a partial result" do
    owner = self()

    for bad <- [
          nil,
          %{"type" => "text"},
          %{"type" => "resource", "resource" => %{"uri" => "docs://one"}}
        ] do
      ctx =
        context(@legacy, fn
          "tools/list", _ ->
            %{"result" => %{"tools" => [@write]}}

          "tools/call", _ ->
            send(owner, :write)
            %{"result" => %{"content" => [%{"type" => "text", "text" => "created"}, bad]}}
        end)

      assert {:ok, [tool]} = MCP.tools(@selection, ctx)
      assert {:error, {:mcp, "docs", :unknown_outcome}} = ToolExecutor.execute(tool, %{}, ctx)
      assert_received :write
      refute_received :write
    end
  end

  defp context(protocol, respond) do
    bypass = Bypass.open()
    client = {__MODULE__, make_ref()}
    Bypass.stub(bypass, "GET", "/mcp", &Plug.Conn.resp(&1, 405, ""))

    Bypass.expect(bypass, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = JSON.decode!(body)

      response =
        case request["method"] do
          "initialize" ->
            %{
              "result" => %{
                "protocolVersion" => @legacy,
                "serverInfo" => %{"name" => "fixture", "version" => "1"},
                "capabilities" => %{
                  "tools" => %{},
                  "tasks" => %{"requests" => %{"tools" => %{"call" => %{}}}}
                }
              }
            }

          "notifications/initialized" ->
            202

          method ->
            respond.(method, request["params"])
        end

      case response do
        status when is_integer(status) ->
          Plug.Conn.resp(conn, status, "")

        payload ->
          data = Map.merge(payload, %{"jsonrpc" => "2.0", "id" => request["id"]})

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.resp(200, JSON.encode!(data))
      end
    end)

    start_supervised!(
      {Client,
       name: client,
       protocol: protocol,
       request_timeout: 2_000,
       transport: {Client.Transport.StreamableHTTP, url: "http://127.0.0.1:#{bypass.port}/mcp"}}
    )

    RunContext.new(%{client: client}, mcp_grants: @selection)
  end
end
