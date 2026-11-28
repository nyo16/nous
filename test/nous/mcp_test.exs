defmodule Nous.MCPTest do
  use ExUnit.Case, async: false

  alias Nous.{Message, Usage}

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
end
