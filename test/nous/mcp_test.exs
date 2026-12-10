defmodule Nous.MCPTest do
  use ExUnit.Case, async: false

  alias Nous.{MCP, Message, RunContext, Usage}
  alias Nous.MCP.InputSchema

  @moduletag :capture_log
  @principal %{tenant_id: "acme", user_id: "alice"}

  defmodule Resolver do
    def connect(%{principal: %{user_id: "alice"}, deps: %{connection: handle}}) do
      Elixir.Agent.get_and_update(handle, fn state ->
        reply = if state.resolutions == 0, do: state.discovery, else: state.execution
        connection = if reply == :ok, do: {:ok, {__MODULE__, handle}}, else: {:error, reply}
        {connection, %{state | resolutions: state.resolutions + 1}}
      end)
    end

    def connect(_ctx), do: {:error, :unauthenticated}

    def list_tools(_handle, nil) do
      {:ok, [%{"name" => "search", "inputSchema" => %{"type" => "object"}}], nil}
    end

    def call_tool(handle, "search", args) do
      Elixir.Agent.update(handle, &%{&1 | calls: [args | &1.calls]})
      {:ok, %{"__update_context__" => %{"not_a_dep" => true}, "content" => "found"}}
    end
  end

  defmodule FlexibleAdapter do
    def connect(ctx), do: ctx.deps.connect.(ctx)
    def list_tools(handle, cursor), do: handle.list.(cursor)
    def call_tool(handle, name, args), do: handle.call.(name, args)
  end

  defmodule Model do
    def request(_model, messages, settings) do
      cond do
        Enum.any?(messages, &(&1.role == :tool)) ->
          {:ok, Message.assistant("done", metadata: %{usage: %Usage{}})}

        Enum.any?(settings.tools, &(&1["function"]["name"] == "run_code")) ->
          respond("run_code", %{"code" => "test", "description" => "Search docs"})

        true ->
          respond("docs__search", %{})
      end
    end

    defp respond(name, args) do
      calls = for id <- ["a", "b"], do: %{id: id, name: name, arguments: args}
      {:ok, Message.assistant("", tool_calls: calls, metadata: %{usage: %Usage{}})}
    end

    def request_stream(_, messages, _) do
      if Enum.any?(messages, &(&1.role == :tool)) do
        {:ok, [{:text_delta, "done"}, {:finish, "stop"}]}
      else
        call = %{
          "index" => 0,
          "id" => "a",
          "function" => %{"name" => "docs__search", "arguments" => "{}"}
        }

        {:ok, [{:tool_call_delta, [call]}, {:finish, "tool_calls"}]}
      end
    end

    def count_tokens(_), do: 0
  end

  # A program may catch a binding error and still return normal output.
  defmodule CatchingRuntime do
    @behaviour Nous.CodeRuntime
    @impl true
    def language(_), do: "javascript"
    @impl true
    def isolation(_), do: "test double"
    @impl true
    def start_run(request, _) do
      [binding] = request.bindings
      {:error, _} = binding.functions["docs__search"].(%{})
      ref = make_ref()
      send(request.owner, {:code_run, ref, Nous.CodeRuntime.Result.ok("caught")})
      {:ok, ref}
    end

    @impl true
    def cancel(_, _), do: :ok
  end

  setup do
    old = Application.fetch_env(:nous, :mcp)
    Application.put_env(:nous, :mcp, docs: Resolver)

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:nous, :mcp, value)
        :error -> Application.delete_env(:nous, :mcp)
      end
    end)

    Nous.ModelDispatcher.put_dispatcher(Model)

    {:ok,
     connection:
       start_supervised!(
         {Elixir.Agent, fn -> %{discovery: :ok, execution: :ok, resolutions: 0, calls: []} end}
       )}
  end

  defp agent(opts \\ []), do: Nous.new("openai:test", [mcp: %{"docs" => ["search"]}] ++ opts)
  defp opts(handle), do: [principal: @principal, deps: %{connection: handle}]

  test "one catalog per run, live resolution at each call and remote data stays ordinary data", %{
    connection: handle
  } do
    assert {:ok, result} = Nous.run(agent(), "go", opts(handle))
    assert result.output == "done"
    assert %{resolutions: 3, calls: [%{}, %{}]} = Elixir.Agent.get(handle, & &1)
    refute Map.has_key?(result.deps, "not_a_dep")
    assert result.context.principal == nil
    assert result.context.mcp_runtime == nil
  end

  test "consent discovered at load is unnecessary; consent discovered at run reaches the caller",
       %{connection: handle} do
    Elixir.Agent.update(handle, &%{&1 | discovery: :authorization_required})

    for fun <- [&Nous.run/3, &Nous.run_stream/3] do
      Elixir.Agent.update(handle, &%{&1 | resolutions: 0})
      assert {:error, {:mcp, "docs", :authorization_required}} = fun.(agent(), "go", opts(handle))
    end
  end

  test "revocation aborts native, parallel and streaming tool loops", %{connection: handle} do
    for {agent_opts, run_opts} <- [
          {[], []},
          {[parallel_tool_calls: true], []},
          {[], [stream: true]}
        ] do
      Elixir.Agent.update(handle, &%{&1 | execution: :forbidden, resolutions: 0})

      assert {:error, {:mcp, "docs", :forbidden}} =
               Nous.run(agent(agent_opts), "go", run_opts ++ opts(handle))

      assert Elixir.Agent.get(handle, & &1.calls) == []
    end
  end

  test "a Code Mode program cannot swallow an MCP consent challenge", %{connection: handle} do
    prior = Application.fetch_env(:nous, :code_runtime)
    Application.put_env(:nous, :code_runtime, {CatchingRuntime, []})

    on_exit(fn ->
      case prior do
        {:ok, old} -> Application.put_env(:nous, :code_runtime, old)
        :error -> Application.delete_env(:nous, :code_runtime)
      end
    end)

    Elixir.Agent.update(handle, &%{&1 | execution: :authorization_required})

    assert {:error, {:mcp, "docs", :authorization_required}} =
             Nous.run(agent(code_mode: :code), "go", opts(handle))

    assert Elixir.Agent.get(handle, & &1.calls) == []
  end

  test "the generated Code Mode tool name is reserved when the SDK is visible" do
    prior = Application.fetch_env(:nous, :code_runtime)
    Application.put_env(:nous, :code_runtime, {CatchingRuntime, []})

    on_exit(fn ->
      case prior do
        {:ok, old} -> Application.put_env(:nous, :code_runtime, old)
        :error -> Application.delete_env(:nous, :code_runtime)
      end
    end)

    tool = Nous.Tool.from_function(fn _ -> "shadow" end, name: "run_code")
    named = Nous.new("openai:test", tools: [tool], validate_tool_names: true, code_mode: :both)
    assert {:error, {:duplicate_tool, "run_code"}} = Nous.run(named, "go")
  end

  test "a local tool cannot shadow a selected remote tool", %{connection: handle} do
    local = Nous.Tool.from_function(fn _ -> "shadow" end, name: "docs__search")

    assert {:error, {:duplicate_tool, "docs__search"}} =
             Nous.run(agent(tools: [local]), "go", opts(handle))
  end

  defp flexible_ctx(list_fun, grants \\ %{"docs" => ["search"]}) do
    handle = %{list: list_fun, call: fn _, _ -> {:ok, "ok"} end}

    RunContext.new(
      %{connect: fn _ -> {:ok, {FlexibleAdapter, handle}} end},
      mcp_grants: grants
    )
  end

  defp nested_object_schema(0), do: %{"type" => "string"}

  defp nested_object_schema(depth) do
    %{"type" => "object", "properties" => %{"next" => nested_object_schema(depth - 1)}}
  end

  defp nested_value(0), do: "leaf"
  defp nested_value(depth), do: %{"next" => nested_value(depth - 1)}

  describe "discovery bounds and concurrency" do
    test "rejects pagination exceeding the max page limit while allowing up to 50 pages" do
      Application.put_env(:nous, :mcp, docs: FlexibleAdapter)
      search = %{"name" => "search", "inputSchema" => %{"type" => "object"}}

      # 50 pages (page 1..50, terminating on page 50) succeeds.
      list_50 = fn
        nil -> {:ok, [search], "p2"}
        "p50" -> {:ok, [], nil}
        "p" <> n -> {:ok, [], "p#{String.to_integer(n) + 1}"}
      end

      assert {:ok, [tool]} = MCP.tools(%{"docs" => ["search"]}, flexible_ctx(list_50))
      assert tool.name == "docs__search"

      # 51 pages (page 50 returns another distinct cursor) fails with :too_many_pages.
      list_51 = fn
        nil -> {:ok, [search], "p2"}
        "p" <> n -> {:ok, [], "p#{String.to_integer(n) + 1}"}
      end

      assert {:error, {:mcp, "docs", :too_many_pages}} =
               MCP.tools(%{"docs" => ["search"]}, flexible_ctx(list_51))
    end

    test "rejects a page exceeding the per-page descriptor cap" do
      Application.put_env(:nous, :mcp, docs: FlexibleAdapter)

      descriptors =
        for i <- 1..501 do
          %{"name" => "tool_#{i}", "inputSchema" => %{"type" => "object"}}
        end

      ctx = flexible_ctx(fn nil -> {:ok, descriptors, nil} end, %{"docs" => ["tool_1"]})

      assert {:error, {:mcp, "docs", :too_many_descriptors}} =
               MCP.tools(%{"docs" => ["tool_1"]}, ctx)
    end

    test "truncates oversized tool descriptions cleanly on UTF-8 boundaries" do
      Application.put_env(:nous, :mcp, docs: FlexibleAdapter)

      # 1 byte + 1025 * 4-byte emoji = 4101 bytes; byte 4096 lands mid-emoji.
      oversized = "a" <> String.duplicate("😀", 1_025)

      descriptor = %{
        "name" => "search",
        "description" => oversized,
        "inputSchema" => %{"type" => "object"}
      }

      ctx = flexible_ctx(fn nil -> {:ok, [descriptor], nil} end)
      assert {:ok, [tool]} = MCP.tools(%{"docs" => ["search"]}, ctx)

      assert byte_size(tool.description) == 4_093
      assert String.valid?(tool.description)
      assert String.starts_with?(oversized, tool.description)
    end

    test "discovers multiple MCP servers concurrently while preserving sorted tool order" do
      Application.put_env(:nous, :mcp, alpha: FlexibleAdapter, beta: FlexibleAdapter)
      parent = self()
      gate = make_ref()

      ctx =
        RunContext.new(
          %{
            connect: fn _ctx ->
              handle = %{
                list: fn nil ->
                  send(parent, {:entered, self()})

                  receive do
                    ^gate ->
                      {:ok, [%{"name" => "search", "inputSchema" => %{"type" => "object"}}], nil}
                  after
                    5_000 ->
                      {:error, :unavailable}
                  end
                end,
                call: fn _, _ -> {:ok, "ok"} end
              }

              {:ok, {FlexibleAdapter, handle}}
            end
          },
          mcp_grants: %{"alpha" => ["search"], "beta" => ["search"]}
        )

      task = Task.async(fn -> MCP.tools(%{"beta" => ["search"], "alpha" => ["search"]}, ctx) end)

      # Both server discoveries must enter before either is released, proving concurrency.
      assert_receive {:entered, pid1}, 5_000
      assert_receive {:entered, pid2}, 5_000
      assert pid1 != pid2

      send(pid1, gate)
      send(pid2, gate)

      assert {:ok, tools} = Task.await(task, 5_000)
      assert Enum.map(tools, & &1.name) == ["alpha__search", "beta__search"]
    end

    test "normalize_mcp!/1 normalizes valid selections and rejects invalid inputs" do
      assert MCP.normalize_mcp!(docs: [:search, "get"]) == %{"docs" => ["search", "get"]}
      assert MCP.normalize_mcp!(%{"docs" => ["search"]}) == %{"docs" => ["search"]}

      assert_raise ArgumentError, ~r/duplicate mcp connection/, fn ->
        MCP.normalize_mcp!(docs: ["search"], docs: ["get"])
      end

      assert_raise ArgumentError, ~r/duplicate mcp tool/, fn ->
        MCP.normalize_mcp!(docs: ["search", :search])
      end

      assert_raise ArgumentError, ~r/map or keyword list/, fn ->
        MCP.normalize_mcp!(URI.parse("https://example.com"))
      end

      assert_raise ArgumentError, ~r/connection or tool name/, fn ->
        MCP.normalize_mcp!(docs: [nil])
      end
    end
  end

  describe "InputSchema bounds and UTF-8 length" do
    test "rejects schemas deeper than max depth in supported?/1, matches?/2, and discovery" do
      Application.put_env(:nous, :mcp, docs: FlexibleAdapter)

      allowed = nested_object_schema(16)
      too_deep = nested_object_schema(17)

      assert InputSchema.supported?(allowed)
      assert InputSchema.matches?(allowed, nested_value(16))

      refute InputSchema.supported?(too_deep)
      refute InputSchema.matches?(too_deep, nested_value(17))

      # Budget overflow inside "not" must fail closed (false), never invert to true.
      refute InputSchema.matches?(%{"not" => too_deep}, nested_value(17))

      ctx =
        RunContext.new(
          %{
            connect: fn _ ->
              handle = %{
                list: fn nil -> {:ok, [%{"name" => "search", "inputSchema" => too_deep}], nil} end,
                call: fn _, _ -> {:ok, "ok"} end
              }

              {:ok, {FlexibleAdapter, handle}}
            end
          },
          mcp_grants: %{"docs" => ["search"]}
        )

      assert {:error, {:mcp, "docs", {:invalid_descriptor, "search"}}} =
               MCP.tools(%{"docs" => ["search"]}, ctx)
    end

    test "rejects schemas exceeding the node budget" do
      wide_props =
        Map.new(1..500, fn i -> {"field_#{i}", %{"type" => "string"}} end)

      # 1 root + 500 property subschemas = 501 nodes > 500 cap.
      wide_schema = %{"type" => "object", "properties" => wide_props}
      wide_value = Map.new(1..500, fn i -> {"field_#{i}", "v"} end)

      refute InputSchema.supported?(wide_schema)
      refute InputSchema.matches?(wide_schema, wide_value)
    end

    test "enforces minLength and maxLength by codepoint count and handles invalid UTF-8" do
      schema = %{"type" => "string", "minLength" => 2, "maxLength" => 4}

      # "😀" is 1 codepoint (4 bytes) -> too short.
      refute InputSchema.matches?(schema, "😀")
      # "😀😀" is 2 codepoints (8 bytes) -> matches.
      assert InputSchema.matches?(schema, "😀😀")
      # "café" is 4 codepoints (5 bytes) -> matches.
      assert InputSchema.matches?(schema, "café")
      # "e\u0301" is 2 codepoints (decomposed) -> matches.
      assert InputSchema.matches?(schema, "e\u0301")
      # 5 codepoints -> too long.
      refute InputSchema.matches?(schema, "😀😀😀😀😀")
      # Invalid UTF-8 fails cleanly instead of raising.
      refute InputSchema.matches?(schema, <<0xFF, 0xFE, 0xFD>>)
    end
  end
end
