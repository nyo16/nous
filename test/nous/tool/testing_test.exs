defmodule Nous.Tool.TestingTest do
  use ExUnit.Case, async: true

  alias Nous.{Message, ToolExecutor, Usage}
  alias Nous.Errors.{ToolError, ToolTimeout}
  alias Nous.Tool.Testing

  @moduletag :capture_log

  @schema %{
    "type" => "object",
    "properties" => %{"query" => %{"type" => "string"}},
    "required" => ["query"]
  }

  test "fixed tools enforce the supplied argument schema before returning the fixture" do
    tool = Testing.mock_tool("search", %{hits: [1]}, parameters: @schema)
    ctx = Testing.test_context()
    assert {:error, %ToolError{}} = ToolExecutor.execute(tool, %{}, ctx)
    assert {:ok, %{hits: [1]}} = ToolExecutor.execute(tool, %{"query" => "alpha"}, ctx)
  end

  test "functional tools see dependencies, usage and retry count" do
    ctx = Testing.test_context(%{limit: 100}, retry: 2, usage: %Usage{total_tokens: 42})

    tool =
      Testing.mock_tool_fn("budget", fn ctx, %{"cost" => cost} ->
        ctx.deps.limit - ctx.usage.total_tokens - cost * ctx.retry
      end)

    assert {:ok, 48} = ToolExecutor.execute(tool, %{"cost" => 5}, ctx)
  end

  test "agent contexts retain messages when a tool turn is appended" do
    ctx =
      Testing.test_agent_context(%{tenant: "blue"},
        system_prompt: "Keep it short",
        messages: [Message.user("Find the total")],
        max_iterations: 1
      )

    ctx = Nous.Agent.Context.add_message(ctx, Message.assistant("42"))
    assert Enum.map(ctx.messages, & &1.content) == ["Find the total", "42"]
    assert ctx.deps.tenant == "blue"
    assert ctx.system_prompt == "Keep it short"

    assert ctx
           |> Nous.Agent.Context.increment_iteration()
           |> Nous.Agent.Context.max_iterations_reached?()
  end

  test "fixed spies return their result and preserve call order and caller context" do
    {tool, calls} = Testing.spy_tool("lookup", result: :found)
    a = Testing.test_context(%{tenant: "a"})
    b = Testing.test_context(%{tenant: "b"})
    assert {:ok, :found} = ToolExecutor.execute(tool, %{"id" => 1}, a)
    assert {:ok, :found} = ToolExecutor.execute(tool, %{"id" => 2}, b)
    assert Testing.get_calls(calls) == [{a, %{"id" => 1}}, {b, %{"id" => 2}}]
    assert Testing.call_count(calls) == 2
    Agent.stop(calls)
  end

  test "a functional spy records failing calls too, and clearing removes the history" do
    {tool, calls} =
      Testing.spy_tool_fn("read", fn ctx, args -> Map.fetch(ctx.deps, args["key"]) end)

    ctx = Testing.test_context(%{"x" => 1})
    assert {:ok, 1} = ToolExecutor.execute(tool, %{"key" => "x"}, ctx)
    assert {:ok, :error} = ToolExecutor.execute(tool, %{"key" => "y"}, ctx)
    assert :ok = Testing.assert_called(calls, %{"key" => "y"})

    assert_raise ExUnit.AssertionError, ~r/called 2 time/, fn ->
      Testing.assert_not_called(calls)
    end

    Testing.clear_calls(calls)
    assert Testing.call_count(calls) == 0
    assert :ok = Testing.assert_not_called(calls)
    Agent.stop(calls)
  end

  test "assert_called matches subsets but distinguishes missing keys from explicit nulls" do
    {tool, calls} = Testing.spy_tool("search")
    ctx = Testing.test_context()
    tool.function.(ctx, %{"query" => "alpha", "limit" => 5})
    assert :ok = Testing.assert_called(calls, %{"query" => "alpha"})

    error =
      assert_raise ExUnit.AssertionError, fn ->
        Testing.assert_called(calls, %{"cursor" => nil})
      end

    assert error.message =~ "cursor"
    assert error.message =~ "alpha"
    tool.function.(ctx, %{"cursor" => nil})
    assert :ok = Testing.assert_called(calls, %{"cursor" => nil})
    Agent.stop(calls)
  end

  test "failing tools raise their configured exception and the executor preserves it" do
    tool = Testing.failing_tool("parse", error: ArgumentError, message: "bad input")

    assert {:error, %ToolError{original_error: %ArgumentError{message: "bad input"}}} =
             ToolExecutor.execute(tool, %{}, Testing.test_context())
  end

  test "error tools return the supplied reason rather than raising" do
    tool = Testing.error_tool("api", {:http_error, 503})
    assert {:error, {:http_error, 503}} = ToolExecutor.execute(tool, %{}, Testing.test_context())
  end

  test "a slow tool past its deadline returns a timeout, not its eventual result" do
    tool = Testing.slow_tool("blocked", 60_000, :late)

    assert {:error, %ToolTimeout{}} =
             ToolExecutor.execute(%{tool | timeout: 1}, %{}, Testing.test_context())
  end

  test "an immediately available slow tool returns its result through the executor" do
    tool = Testing.slow_tool("ready", 0, {:ok, :ready})
    assert {:ok, :ready} = ToolExecutor.execute(tool, %{}, Testing.test_context())
  end
end
