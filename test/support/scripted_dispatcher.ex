defmodule Nous.Test.ScriptedDispatcher do
  @moduledoc false
  # A model dispatcher driven by a script the test installs in its own process.
  #
  # The script is a function of the request's message list, or a list of
  # replies consumed in order. It lives in the installing process's dictionary
  # and is found through `Nous.CallerLookup`, so it follows the run into every
  # `Task` the runner fans out and concurrent tests never see each other's.
  # It does NOT follow a `GenServer.start_link/3`.

  alias Nous.{Message, Usage}
  alias Nous.Errors.ModelError

  @script_key {__MODULE__, :script}
  @stream_key {__MODULE__, :stream}

  @type reply ::
          String.t()
          | {:tool_calls, [{String.t(), map()}]}
          | {:ok, Message.t()}
          | {:error, term()}

  @doc """
  Installs `script` for the calling process and makes this module its dispatcher.

  A list is consumed one reply per model request; running past its end yields a
  `ModelError`, so an unexpected extra request fails the run instead of hanging.
  """
  @spec install((list() -> reply()) | [reply()]) :: :ok
  def install(script) when is_function(script, 1) do
    Process.put(@script_key, script)
    Nous.ModelDispatcher.put_dispatcher(__MODULE__)
  end

  def install(replies) when is_list(replies) do
    cursor = :atomics.new(1, signed: false)
    replies = List.to_tuple(replies)

    install(fn _messages ->
      index = :atomics.add_get(cursor, 1, 1)

      if index <= tuple_size(replies) do
        elem(replies, index - 1)
      else
        {:error, ModelError.exception(message: "script exhausted at request #{index}")}
      end
    end)
  end

  @doc "Installs the event list `request_stream/3` answers with."
  @spec install_stream([term()]) :: :ok
  def install_stream(events) when is_list(events) do
    Process.put(@stream_key, events)
    Nous.ModelDispatcher.put_dispatcher(__MODULE__)
  end

  @doc "A plain-text assistant reply."
  @spec text(String.t()) :: {:ok, Message.t()}
  def text(content) when is_binary(content), do: {:ok, build([{:text, content}])}

  @doc "An assistant reply calling each `{name, arguments}` in order."
  @spec tool_calls([{String.t(), map()}]) :: {:ok, Message.t()}
  def tool_calls(calls) when is_list(calls) do
    parts =
      calls
      |> Enum.with_index(1)
      |> Enum.map(fn {{name, arguments}, index} ->
        id = "call_#{name}_#{index}_#{System.unique_integer([:positive])}"
        {:tool_call, %{id: id, name: name, arguments: arguments}}
      end)

    {:ok, build(parts)}
  end

  @doc "A provider failure."
  @spec model_error(String.t()) :: {:error, ModelError.t()}
  def model_error(message), do: {:error, ModelError.exception(message: message, provider: :test)}

  @doc "Text of the first user message in a request, the usual key for routing a script."
  @spec user_text([Message.t()]) :: String.t() | nil
  def user_text(messages) do
    Enum.find_value(messages, fn
      %Message{role: :user, content: content} when is_binary(content) -> content
      _ -> nil
    end)
  end

  @doc "Text of the system message in a request."
  @spec system_text([Message.t()]) :: String.t() | nil
  def system_text(messages) do
    Enum.find_value(messages, fn
      %Message{role: :system, content: content} when is_binary(content) -> content
      _ -> nil
    end)
  end

  @doc "Contents of every tool-result message in a request, oldest first."
  @spec tool_results([Message.t()]) :: [term()]
  def tool_results(messages) do
    for %Message{role: :tool, content: content} <- messages, do: content
  end

  # Dispatcher callbacks

  def request(_model, messages, _settings) do
    case Nous.CallerLookup.lookup(@script_key) do
      nil -> model_error("no script installed")
      script -> script.(messages) |> normalize()
    end
  end

  def request_stream(_model, _messages, _settings) do
    case Nous.CallerLookup.lookup(@stream_key) do
      nil -> model_error("no stream script installed")
      events -> {:ok, events}
    end
  end

  def count_tokens(_messages), do: 10

  defp normalize(content) when is_binary(content), do: text(content)
  defp normalize({:tool_calls, calls}), do: tool_calls(calls)
  defp normalize({:ok, %Message{}} = reply), do: reply
  defp normalize({:error, _} = reply), do: reply

  defp build(parts) do
    Message.from_legacy(%{
      parts: parts,
      usage: %Usage{input_tokens: 10, output_tokens: 5, total_tokens: 15, requests: 1},
      model_name: "scripted",
      timestamp: DateTime.utc_now()
    })
  end
end
