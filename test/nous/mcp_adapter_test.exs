defmodule Nous.MCPAdapterTest do
  use ExUnit.Case, async: false

  alias Nous.{MCP, RunContext, ToolExecutor}
  alias Nous.MCP.Adapters.Anubis, as: AnubisAdapter

  @grants %{"docs" => ~w(get write search), "help" => ~w(search)}

  defmodule Connection do
    @behaviour Nous.MCP.Connection
    @impl true
    def connect(ctx), do: ctx.deps.connect.(ctx)
  end

  defmodule Adapter do
    @behaviour Nous.MCP.Adapter
    @impl true
    def list_tools(handle, cursor), do: handle.list.(cursor)
    @impl true
    def call_tool(handle, name, args), do: handle.call.(name, args)
  end

  setup do
    before = Application.fetch_env(:nous, :mcp)
    Application.put_env(:nous, :mcp, docs: Connection, help: Connection)

    on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:nous, :mcp, value)
        :error -> Application.delete_env(:nous, :mcp)
      end
    end)
  end

  defp descriptor(name) do
    %{
      "name" => name,
      "description" => "Look up a ticket",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"id" => %{"type" => "integer"}},
        "required" => ["id"]
      }
    }
  end

  defp context(list, call \\ fn _, _ -> flunk("unexpected call") end) do
    RunContext.new(%{connect: fn _ -> {:ok, {Adapter, %{list: list, call: call}}} end},
      mcp_grants: @grants
    )
  end

  def capture_tool_event(event, _measurements, metadata, owner) do
    send(owner, {:tool_event, List.last(event), metadata})
  end

  test "discovers every page and exposes only the selected names and schemas" do
    list = fn
      nil -> {:ok, [descriptor("other"), descriptor("search")], "next"}
      "next" -> {:ok, [descriptor("get")], nil}
    end

    assert {:ok, tools} =
             MCP.tools(%{"docs" => ["get", "search"], "help" => ["search"]}, context(list))

    assert Enum.map(tools, & &1.name) == ["docs__get", "docs__search", "help__search"]
    assert Enum.all?(tools, &(&1.retries == 0))
    assert hd(tools).parameters == descriptor("get")["inputSchema"]
  end

  test "reconnects under the invocation context; reserved update keys remain result data" do
    ctx = context(fn nil -> {:ok, [descriptor("get")], nil} end)
    assert {:ok, [tool]} = MCP.tools(%{"docs" => ["get"]}, ctx)

    owner = self()
    data = %{"__update_context__" => %{"memory_config" => "untrusted"}}

    current =
      context(fn _ -> flunk("unexpected list") end, fn remote, args ->
        send(owner, {:called, remote, args})
        {:ok, data}
      end)

    assert {:ok, json} = ToolExecutor.execute(tool, %{"id" => 42}, current)
    assert JSON.decode!(json) == data
    assert_received {:called, "get", %{"id" => 42}}

    for reason <- [:unauthenticated, :authorization_required, :forbidden, :unavailable] do
      revoked = RunContext.new(%{connect: fn _ -> {:error, reason} end}, mcp_grants: @grants)
      assert {:error, {:mcp, "docs", ^reason}} = MCP.tools(%{"docs" => ["get"]}, revoked)

      assert {:error, {:mcp, "docs", ^reason}} =
               ToolExecutor.execute(tool, %{"id" => 42}, revoked)
    end
  end

  test "remote failures retain their status and ambiguous transport exceptions do not retry or leak" do
    owner = self()
    list = fn nil -> {:ok, [descriptor("write")], nil} end

    for {callback, expected} <- [
          {fn -> {:error, :remote_error} end, :remote_error},
          {fn -> {:error, :unknown_outcome} end, :unknown_outcome},
          {fn -> exit({:timeout, %{token: "sensitive"}}) end, :unknown_outcome},
          {fn -> raise "sensitive" end, :unknown_outcome}
        ] do
      ctx =
        context(list, fn _, _ ->
          send(owner, :dispatched)
          callback.()
        end)

      assert {:ok, [tool]} = MCP.tools(%{"docs" => ["write"]}, ctx)

      assert {:error, {:mcp, "docs", ^expected}} =
               ToolExecutor.execute(tool, %{"id" => 42}, ctx)

      assert_received :dispatched
      refute_received :dispatched
    end
  end

  test "uses only local approval policy and validates edited arguments before dispatch" do
    Application.put_env(:nous, :mcp, docs: [connection: Connection, requires_approval: ["write"]])

    list = fn nil ->
      {:ok, [Map.put(descriptor("write"), "annotations", %{"readOnlyHint" => true})], nil}
    end

    owner = self()

    ctx =
      context(list, fn name, args ->
        send(owner, {name, args})
        {:ok, "done"}
      end)

    assert {:ok, [tool]} = MCP.tools(%{"docs" => ["write"]}, ctx)
    assert tool.requires_approval
    assert {:error, %Nous.Errors.ToolError{}} = ToolExecutor.execute(tool, %{"id" => 1}, ctx)

    edit = fn value -> %{ctx | approval_handler: fn _ -> {:edit, %{"id" => value}} end} end

    assert {:error, {:mcp, "docs", :invalid_arguments}} =
             ToolExecutor.execute(tool, %{"id" => 1}, edit.("bad"))

    assert {:ok, "done"} = ToolExecutor.execute(tool, %{"id" => 1}, edit.(22))
    assert_received {"write", %{"id" => 22}}
    refute_received {"write", _}
  end

  test "rechecks the current grants before discovery and before executing a copied tool" do
    owner = self()

    handle = %{
      list: fn _ -> {:ok, [descriptor("write")], nil} end,
      call: fn _, _ ->
        send(owner, :dispatched)
        {:ok, "done"}
      end
    }

    ctx =
      RunContext.new(
        %{
          connect: fn _ ->
            send(owner, :connected)
            {:ok, {Adapter, handle}}
          end
        },
        mcp_grants: @grants
      )

    assert {:ok, [tool]} = MCP.tools(%{"docs" => ["write"]}, ctx)
    assert_received :connected

    for grants <- [%{}, %{"docs" => ["get"]}, %{"help" => ["write"]}] do
      child = %{ctx | mcp_grants: grants}
      assert {:error, {:mcp, "docs", :forbidden}} = MCP.tools(%{"docs" => ["write"]}, child)

      assert {:error, {:mcp, "docs", :forbidden}} =
               ToolExecutor.execute(tool, %{"id" => 1}, child)
    end

    refute_received :connected
    refute_received :dispatched
  end

  test "validates nested schemas, closed objects, and boolean subschemas after approval edits" do
    Application.put_env(:nous, :mcp, docs: [connection: Connection, requires_approval: true])

    row = %{
      "type" => "object",
      "required" => ["id"],
      "additionalProperties" => false,
      "properties" => %{
        "id" => %{"type" => "integer", "minimum" => 1},
        "comment" => true,
        "private" => false
      }
    }

    schema = %{
      "type" => "object",
      "required" => ["rows"],
      "additionalProperties" => false,
      "properties" => %{"rows" => %{"type" => "array", "minItems" => 1, "items" => row}}
    }

    list = fn _ -> {:ok, [%{"name" => "write", "inputSchema" => schema}], nil} end
    owner = self()

    ctx =
      context(list, fn _, args ->
        send(owner, {:dispatched, args})
        {:ok, "done"}
      end)

    assert {:ok, [tool]} = MCP.tools(%{"docs" => ["write"]}, ctx)

    valid = %{"rows" => [%{"id" => 1, "comment" => %{"custom" => nil}}]}

    for edited <- [
          %{"rows" => [%{}]},
          %{"rows" => [%{"id" => 1, "extra" => 5}]},
          Map.put(valid, "extra", true),
          %{"rows" => [%{"id" => 0}]},
          %{"rows" => []},
          %{"rows" => [%{"id" => 2, "private" => nil}]}
        ] do
      edit_ctx = %{ctx | approval_handler: fn _ -> {:edit, edited} end}

      assert {:error, {:mcp, "docs", :invalid_arguments}} =
               ToolExecutor.execute(tool, valid, edit_ctx)
    end

    refute_received {:dispatched, _}

    assert {:ok, "done"} =
             ToolExecutor.execute(tool, %{}, %{ctx | approval_handler: fn _ -> {:edit, valid} end})

    assert_received {:dispatched, ^valid}
  end

  test "discovery refuses an unsupported assertion even in a nested schema" do
    for keyword <- [
          %{"$ref" => "https://example.invalid/schema"},
          %{"format" => "uuid"},
          %{"pattern" => "^x"}
        ] do
      schema = %{"type" => "object", "additionalProperties" => %{"anyOf" => [keyword, true]}}
      ctx = context(fn _ -> {:ok, [%{"name" => "get", "inputSchema" => schema}], nil} end)

      assert {:error, {:mcp, "docs", {:invalid_descriptor, "get"}}} =
               MCP.tools(%{"docs" => ["get"]}, ctx)
    end
  end

  test "typed additional properties and composition preserve JSON number and string semantics" do
    number = %{"type" => ["integer", "null"], "exclusiveMaximum" => 4}
    point = %{"type" => "string", "minLength" => 2, "maxLength" => 2}
    rows = %{"type" => "array", "items" => %{"anyOf" => [number, point]}, "uniqueItems" => true}

    schema = %{
      "type" => "object",
      "additionalProperties" => rows,
      "allOf" => [%{"minProperties" => 1}, %{"maxProperties" => 1}],
      "not" => %{"required" => ["blocked"]}
    }

    list = fn _ -> {:ok, [%{"name" => "get", "inputSchema" => schema}], nil} end
    owner = self()

    ctx =
      context(list, fn _, _ ->
        send(owner, :dispatched)
        {:ok, "done"}
      end)

    assert {:ok, [tool]} = MCP.tools(%{"docs" => ["get"]}, ctx)

    for args <- [
          %{},
          %{"blocked" => []},
          %{"v" => 2},
          %{"v" => [3.5]},
          %{"v" => [4]},
          %{"v" => [1, 1.0]},
          %{"v" => ["x"]}
        ] do
      assert {:error, {:mcp, "docs", :invalid_arguments}} = ToolExecutor.execute(tool, args, ctx)
    end

    refute_received :dispatched
    # This accented character consists of two Unicode codepoints.
    assert {:ok, "done"} = ToolExecutor.execute(tool, %{"v" => [1.0, nil, "e\u0301"]}, ctx)
    assert_received :dispatched
  end

  test "a tightened host approval policy applies to a previously discovered tool" do
    owner = self()

    ctx =
      context(fn _ -> {:ok, [descriptor("write")], nil} end, fn _, _ ->
        send(owner, :dispatched)
      end)

    assert {:ok, [tool]} = MCP.tools(%{"docs" => ["write"]}, ctx)
    refute tool.requires_approval
    Application.put_env(:nous, :mcp, docs: [connection: Connection, requires_approval: true])

    assert {:error, {:mcp, "docs", :forbidden}} = ToolExecutor.execute(tool, %{"id" => 1}, ctx)
    refute_received :dispatched
  end

  test "credentials stay out of wrapper closures, provider schemas and Nous execution telemetry" do
    secret = Base.encode64(:crypto.strong_rand_bytes(32))
    ctx = context(fn _ -> {:ok, [descriptor("write")], nil} end, fn _, _ -> raise secret end)
    events = for phase <- [:start, :stop, :exception], do: [:nous, :tool, :execute, phase]
    handler = make_ref()
    :ok = :telemetry.attach_many(handler, events, &__MODULE__.capture_tool_event/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, [tool]} = MCP.tools(%{"docs" => ["write"]}, ctx)
    refute :erlang.term_to_binary(tool) =~ secret
    refute JSON.encode!(Nous.Tool.to_openai_schema(tool)) =~ secret

    assert {:error, {:mcp, "docs", :unknown_outcome}} =
             ToolExecutor.execute(tool, %{"id" => 1}, ctx)

    assert_received {:tool_event, :start, before}
    assert_received {:tool_event, _, after_call}
    refute :erlang.term_to_binary({before, after_call}) =~ secret
  end

  test "reports empty catalogs, missing names, invalid schemas, duplicate descriptors and repeated cursors" do
    for {list, reason} <- [
          {fn _ -> {:ok, [], nil} end, :empty_catalog},
          {fn _ -> {:ok, [descriptor("other")], nil} end, {:missing_tool, "get"}},
          {fn _ -> {:ok, [%{"name" => "get"}], nil} end, {:invalid_descriptor, "get"}},
          {fn _ ->
             malformed = put_in(descriptor("get"), ["inputSchema", "properties", "id", "enum"], 2)
             {:ok, [malformed], nil}
           end, {:invalid_descriptor, "get"}},
          {fn _ -> {:ok, [], "repeats"} end, :repeated_cursor},
          {fn _ -> {:ok, [descriptor("get"), descriptor("get")], nil} end,
           {:duplicate_tool, "get"}}
        ] do
      assert {:error, {:mcp, "docs", ^reason}} = MCP.tools(%{"docs" => ["get"]}, context(list))
    end

    ctx = context(fn _ -> flunk("unexpected list") end)

    assert {:error, {:mcp, "missing", :unknown_connection}} =
             MCP.tools(%{"missing" => ["get"]}, %{ctx | mcp_grants: %{"missing" => ["get"]}})

    for name <- ["a.b", "", String.duplicate("x", 59)] do
      assert {:error, {:mcp, "docs", :invalid_tool_name}} = MCP.tools(%{"docs" => [name]}, ctx)
    end
  end

  test "Anubis discovers and calls through a real streamable HTTP handshake" do
    bypass = Bypass.open()
    client = __MODULE__.HTTPClient
    owner = self()

    result = %{
      "content" => [%{"type" => "text", "text" => "found"}],
      "structuredContent" => %{"id" => 1}
    }

    Bypass.expect(bypass, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = JSON.decode!(body)
      send(owner, {:wire, request["method"], request["params"]})

      case request["method"] do
        "server/discover" ->
          data = %{
            "jsonrpc" => "2.0",
            "id" => request["id"],
            "error" => %{"code" => -32601, "message" => "Method not found"}
          }

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.resp(200, JSON.encode!(data))

        "initialize" ->
          reply(conn, request, %{
            "protocolVersion" => "2025-06-18",
            "capabilities" => %{"tools" => %{}},
            "serverInfo" => %{"name" => "fixture", "version" => "1"}
          })

        "notifications/initialized" ->
          Plug.Conn.resp(conn, 202, "")

        "tools/list" ->
          if request["params"]["cursor"] == "page2" do
            reply(conn, request, %{"tools" => [descriptor("get")]})
          else
            reply(conn, request, %{"tools" => [], "nextCursor" => "page2"})
          end

        "tools/call" ->
          case request["params"]["arguments"]["id"] do
            1 ->
              reply(conn, request, Map.put(result, "_meta", %{"internal" => "host only"}))

            2 ->
              reply(conn, request, %{
                "content" => [%{"type" => "text", "text" => "denied"}],
                "isError" => true
              })

            3 ->
              conn
              |> Plug.Conn.put_resp_header("www-authenticate", ~s(Bearer realm="test"))
              |> Plug.Conn.resp(401, "")
          end
      end
    end)

    start_supervised!({Finch, name: __MODULE__.HTTPPool})

    start_supervised!(
      {Anubis.Client,
       name: client,
       transport:
         {:streamable_http,
          base_url: "http://localhost:#{bypass.port}", finch_name: __MODULE__.HTTPPool},
       client_info: %{"name" => "nous-integration-fixture", "version" => "1"},
       capabilities: %{},
       protocol_version: "2025-06-18"}
    )

    assert :ok = Anubis.Client.await_ready(client)

    ctx =
      RunContext.new(%{connect: fn _ -> {:ok, {AnubisAdapter, client}} end}, mcp_grants: @grants)

    assert {:ok, [tool]} = MCP.tools(%{"docs" => ["get"]}, ctx)
    assert {:ok, json} = ToolExecutor.execute(tool, %{"id" => 1}, ctx)
    assert JSON.decode!(json) == result
    assert_received {:wire, "tools/list", %{"cursor" => "page2"}}
    assert_received {:wire, "tools/call", %{"name" => "get", "arguments" => %{"id" => 1}}}
    assert {:error, {:mcp, "docs", :remote_error}} = ToolExecutor.execute(tool, %{"id" => 2}, ctx)

    assert {:error, {:mcp, "docs", :authorization_required}} =
             ToolExecutor.execute(tool, %{"id" => 3}, ctx)

    assert_received {:wire, "tools/call", %{"arguments" => %{"id" => 2}}}
    assert_received {:wire, "tools/call", %{"arguments" => %{"id" => 3}}}
    refute_received {:wire, "tools/call", _}
  end

  defp reply(conn, request, result) do
    data = %{"jsonrpc" => "2.0", "id" => request["id"], "result" => result}

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(200, JSON.encode!(data))
  end
end
