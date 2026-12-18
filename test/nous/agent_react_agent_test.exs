defmodule Nous.AgentReActTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Nous.{ReActAgent, Tool}
  alias Nous.Errors.MaxIterationsExceeded
  alias Nous.Test.ScriptedDispatcher, as: Script
  alias Nous.Tool.Testing

  @moduletag :capture_log

  defp agent(opts \\ []), do: ReActAgent.new("openai:scripted", opts)
  defp call(name, args), do: {:tool_calls, [{name, args}]}
  defp finish(answer), do: call("final_answer", %{"answer" => answer})

  defp observations(result, name) do
    for %{role: :tool, name: ^name, content: content} <- result.all_messages, do: content
  end

  test "planning instructions accompany the user task and observations reach the next request" do
    Script.install(fn messages ->
      case Script.tool_results(messages) do
        [] ->
          assert Script.system_text(messages) =~ "plan"
          assert Script.system_text(messages) =~ "Use metric units"
          call("plan", %{"task" => Script.user_text(messages)})

        [observation] ->
          assert JSON.decode!(observation)["success"]
          finish("50 square meters")
      end
    end)

    prompt = "Calculate the area of a 5 by 10 meter rectangle"
    assert {:ok, result} = ReActAgent.run(agent(instructions: "Use metric units"), prompt)
    assert [%{task: ^prompt}] = result.deps.plans
    assert result.metadata.plans_count == 1
    assert result.output == "50 square meters"
  end

  test "todos survive separate requests, and the list and final summary agree on progress" do
    Script.install([
      call("add_todo", %{"item" => "Say hello"}),
      call("add_todo", %{"item" => "Say goodbye"}),
      call("complete_todo", %{"id" => 1}),
      call("list_todos", %{}),
      finish("Hello")
    ])

    assert {:ok, result} = ReActAgent.run(agent(), "Track two greetings and finish the first")
    [listing] = observations(result, "list_todos")

    assert %{
             "todos" => [
               %{"item" => "Say hello", "status" => "completed"},
               %{"item" => "Say goodbye", "status" => "pending"}
             ],
             "stats" => %{"completed" => 1, "pending" => 1}
           } = JSON.decode!(listing)

    assert %{todos_completed: 1, todos_pending: 1} = result.metadata
    assert result.output == "Hello"
  end

  test "records an intermediate calculation without losing the final answer" do
    Script.install([call("note", %{"content" => "7 * 8 = 56"}), finish("56")])
    assert {:ok, result} = ReActAgent.run(agent(), "Calculate and note 7 * 8")
    assert [%{content: "7 * 8 = 56"}] = result.deps.notes
    assert result.metadata.notes_count == 1
    assert result.output == "56"
  end

  test "final_answer closes the loop even on the last permitted request" do
    Script.install([finish("4")])
    assert {:ok, result} = ReActAgent.run(agent(), "2 + 2?", max_iterations: 1)
    assert result.output == "4"
    assert result.iterations == 1
    assert [response] = observations(result, "final_answer")
    assert JSON.decode!(response)["final_answer"] == "4"
  end

  test "an agent's iteration ceiling applies unless the run overrides it" do
    agent = agent(max_iterations: 1)
    script = [call("plan", %{"task" => "Calculate"}), finish("8")]
    Script.install(script)

    assert {:error, %MaxIterationsExceeded{max_iterations: 1}} =
             ReActAgent.run(agent, "5 + 3?")

    Script.install(script)
    assert {:ok, %{output: "8"}} = ReActAgent.run(agent, "5 + 3?", max_iterations: 2)
  end

  test "a custom tool sees both runtime dependencies and the preceding plan" do
    weather =
      Testing.mock_tool_fn("weather", fn ctx, %{"city" => city} ->
        [%{task: task}] = ctx.deps.plans
        "#{task}: #{city} #{ctx.deps.temperature}"
      end)

    Script.install([
      call("plan", %{"task" => "Forecast"}),
      call("weather", %{"city" => "Tokyo"}),
      finish("Sunny")
    ])

    assert {:ok, result} =
             ReActAgent.run(agent(tools: [weather]), "Tokyo?", deps: %{temperature: "22 C"})

    assert observations(result, "weather") == ["Forecast: Tokyo 22 C"]
    assert result.output == "Sunny"
  end

  test "multi-step calculations can complete their corresponding todos" do
    calculate =
      Tool.from_function(
        fn
          _ctx, %{"op" => "add", "a" => a, "b" => b} -> a + b
          _ctx, %{"op" => "multiply", "a" => a, "b" => b} -> a * b
        end,
        name: "calculate"
      )

    Script.install([
      call("plan", %{"task" => "(5 + 3) * 2"}),
      call("add_todo", %{"item" => "Add"}),
      call("add_todo", %{"item" => "Multiply"}),
      call("calculate", %{"op" => "add", "a" => 5, "b" => 3}),
      call("complete_todo", %{"item" => "add"}),
      call("calculate", %{"op" => "multiply", "a" => 8, "b" => 2}),
      call("complete_todo", %{"item" => "multiply"}),
      finish("16")
    ])

    assert {:ok, result} = ReActAgent.run(agent(tools: [calculate]), "Solve (5 + 3) * 2")
    assert observations(result, "calculate") == ["8", "16"]
    assert %{todos_completed: 2, todos_pending: 0, plans_count: 1} = result.metadata
    assert result.output == "16"
  end

  test "duplicate calls warn and the iteration cap still terminates a looping model" do
    static = Testing.mock_tool("static_tool", "Same result every time")
    Script.install(fn _ -> call("static_tool", %{}) end)

    log =
      capture_log(fn ->
        assert {:error, %MaxIterationsExceeded{max_iterations: 2}} =
                 ReActAgent.run(agent(tools: [static]), "Check again", max_iterations: 2)
      end)

    assert log =~ "duplicate tool call static_tool"
  end

  test "streaming forwards deltas and completes with their concatenation" do
    Script.install_stream([{:text_delta, "1"}, {:text_delta, "2"}, {:finish, "stop"}])
    assert {:ok, stream} = ReActAgent.run_stream(agent(), "What is 3 * 4?")

    assert [
             {:text_delta, "1"},
             {:text_delta, "2"},
             {:finish, "stop"},
             {:complete, %{output: "12"}}
           ] = Enum.to_list(stream)
  end

  test "research interleaves searches with observations before answering" do
    search =
      Testing.mock_tool_fn("search", fn _ctx, %{"query" => query} ->
        Map.fetch!(%{"Elixir" => "functional language", "Phoenix" => "web framework"}, query)
      end)

    Script.install([
      call("plan", %{"task" => "Identify language and framework"}),
      call("search", %{"query" => "Elixir"}),
      call("note", %{"content" => "Elixir is functional"}),
      call("search", %{"query" => "Phoenix"}),
      call("note", %{"content" => "Phoenix is a web framework"}),
      finish("Phoenix is a web framework for Elixir.")
    ])

    assert {:ok, result} = ReActAgent.run(agent(tools: [search]), "Research Elixir and Phoenix")
    assert observations(result, "search") == ["functional language", "web framework"]
    assert %{plans_count: 1, notes_count: 2} = result.metadata
    assert result.output == "Phoenix is a web framework for Elixir."
  end
end
