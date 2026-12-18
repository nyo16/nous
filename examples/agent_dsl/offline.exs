defmodule NousExamples.Offline do
  @moduledoc """
  Scripted model for these four examples. Tool execution, permission checks,
  MCP discovery and memory run through Nous. Pass `--live` to use the
  declared chat provider with your own credentials.
  """
  alias Nous.{Message, Usage}

  def run(agent, task_or_opts \\ [], opts \\ []) do
    {:ok, result} =
      if "--live" in System.argv() do
        Nous.run(agent, task_or_opts, opts)
      else
        Task.async(fn ->
          Nous.ModelDispatcher.put_dispatcher(__MODULE__)
          Nous.run(agent, task_or_opts, opts)
        end)
        |> Task.await(:infinity)
      end

    IO.puts(result.output)
    result
  end

  def request(_model, messages, _settings) do
    last = List.last(messages)

    response =
      if last.role == :tool, do: answer(messages), else: start(Message.extract_text(last))

    {:ok, %{response | metadata: %{usage: %Usage{requests: 1}}}}
  end

  def request_stream(_, _, _), do: {:error, :not_supported}
  def count_tokens(_), do: 0

  defp start("Ask what I shipped" <> _),
    do: Message.assistant("What did you ship, what's next, and what's blocked?")

  defp start("How many miles" <> _), do: calls([{"miles", %{"km" => 42.2}}])

  defp start("Check the unreleased" <> _),
    do: calls([{"file_read", %{"file_path" => "CHANGELOG.md", "limit" => 20}}])

  defp start("Draft a reply" <> _),
    do:
      calls([
        {"helpdesk__get_ticket", %{"id" => "1842"}},
        {"docs__search", %{"query" => "password"}},
        {"recall", %{"query" => "Preferred language: Spanish"}}
      ])

  defp answer(messages) do
    results =
      for %{role: :tool} = message <- messages, into: %{}, do: {message.name, message.content}

    cond do
      result = results["miles"] ->
        Message.assistant("#{Float.round(String.to_float(to_string(result)), 1)} miles")

      Map.has_key?(results, "file_read") ->
        Message.assistant(
          "I read CHANGELOG.md. Compare the Unreleased entries with the changes in lib/."
        )

      Map.has_key?(results, "docs__fetch") ->
        Message.assistant(
          "Usa «Olvidé mi contraseña» en la página de inicio de sesión. Fuente: password-reset."
        )

      is_binary(results["docs__search"]) and results["docs__search"] =~ "\npassword-reset\n" ->
        calls([{"docs__fetch", %{"page" => "password-reset"}}])
    end
  end

  defp calls(tools) do
    calls = Enum.map(tools, fn {name, args} -> %{id: name, name: name, arguments: args} end)
    Message.assistant("", tool_calls: calls)
  end
end
