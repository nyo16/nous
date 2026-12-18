defmodule Nous.Test.StreamSequence do
  @moduledoc false
  # Each turn in a streaming tool loop opens a new stream.
  alias Nous.Test.ScriptedDispatcher

  @key {__MODULE__, :streams}

  def install([events]), do: ScriptedDispatcher.install_stream(events)

  def install(streams) do
    Process.put(@key, {:atomics.new(1, []), List.to_tuple(streams)})
    Nous.ModelDispatcher.put_dispatcher(__MODULE__)
  end

  def request_stream(_model, _messages, _settings) do
    {cursor, streams} = Nous.CallerLookup.lookup(@key)
    index = :atomics.add_get(cursor, 1, 1)

    if index <= tuple_size(streams) do
      {:ok, elem(streams, index - 1)}
    else
      ScriptedDispatcher.model_error("stream script exhausted at request #{index}")
    end
  end

  def request(_, _, _), do: ScriptedDispatcher.model_error("expected a streaming request")
  defdelegate count_tokens(messages), to: ScriptedDispatcher
end
