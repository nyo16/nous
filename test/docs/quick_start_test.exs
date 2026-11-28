defmodule Nous.Docs.QuickStartTest do
  use ExUnit.Case, async: true

  alias Nous.{DocSnippets, Message, Usage}

  defmodule ForecastModel do
    def request(_model, messages, settings) do
      case List.last(messages) do
        %Message{role: :tool} = result ->
          {:ok, Message.assistant(Message.extract_text(result), metadata: %{usage: %Usage{}})}

        %Message{role: :user} ->
          [%{"function" => schema}] = settings.tools
          %{"name" => "get_weather", "parameters" => parameters} = schema

          %{"required" => ["city"], "properties" => %{"city" => %{"type" => "string"}}} =
            parameters

          call = %{id: "forecast", name: "get_weather", arguments: %{"city" => "Tokyo"}}
          {:ok, Message.assistant("", tool_calls: [call], metadata: %{usage: %Usage{}})}
      end
    end

    def request_stream(_model, messages, _settings) do
      case List.last(messages) do
        %Message{content: "provider unavailable"} ->
          {:error, :unavailable}

        %Message{role: :tool} = result ->
          {:ok, [{:text_delta, Message.extract_text(result)}, {:finish, "stop"}]}

        %Message{role: :user} ->
          call = %{
            "index" => 0,
            "id" => "forecast",
            "function" => %{
              "name" => "get_weather",
              "arguments" => ~s({"city":"Tokyo"})
            }
          }

          {:ok, [{:tool_call_delta, [call]}, {:finish, "tool_calls"}]}
      end
    end

    def count_tokens(_), do: 0
  end

  setup_all do
    Code.eval_string(snippet("README.md", "defmodule MyApp.Weather"))
    :ok
  end

  test "the published quick start sends the tool contract and returns the forecast" do
    Nous.ModelDispatcher.put_dispatcher(ForecastModel)
    {_value, bindings} = Code.eval_string(snippet("README.md", "result.output"))
    result = Keyword.fetch!(bindings, :result)
    assert result.output =~ "Tokyo: cloudy, 18°C"
    assert result.usage.tool_calls == 1
    [tool] = Keyword.fetch!(bindings, :agent).tools

    assert {:error, {:missing_required, ["city"]}} =
             Nous.Tool.Validator.validate(%{}, tool.parameters)
  end

  test "the published streaming invocation sends tool results and deltas to the view" do
    task = stream_in_task("Check Tokyo")
    assert_receive {:tool_result, %{name: "get_weather", result: forecast}}, 1000
    assert forecast =~ "Tokyo: cloudy, 18°C"
    assert_receive {:agent_delta, ^forecast}
    assert_receive {:agent_complete, %{output: ^forecast}}
    assert {:ok, %{output: ^forecast}} = Task.await(task)
  end

  test "a failed stream returns an error to the LiveView task" do
    task = stream_in_task("provider unavailable")
    assert {:error, _} = Task.await(task)
  end

  defp stream_in_task(prompt) do
    Nous.ModelDispatcher.put_dispatcher(ForecastModel)
    code = snippet("README.md", "notify_pid: view")
    view = self()
    tool = apply(MyApp.Weather, :tool, [])
    agent = Nous.new("openai:gpt-4o-mini", tools: [tool])

    Task.async(fn ->
      {result, _bindings} = Code.eval_string(code, agent: agent, prompt: prompt, view: view)
      result
    end)
  end

  defp snippet(path, marker) do
    [snippet] = Enum.filter(DocSnippets.elixir_fences(path), &String.contains?(&1.code, marker))
    snippet.code
  end
end
