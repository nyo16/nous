defmodule Nous.Test.CapturingDispatcher do
  @moduledoc false
  # Scripts see the messages only. Use this dispatcher for contracts on the
  # model or provider settings that travel alongside them.
  alias Nous.Test.ScriptedDispatcher

  @key {__MODULE__, :capture}

  def install(text \\ "ok") do
    Process.put(@key, {self(), text})
    Nous.ModelDispatcher.put_dispatcher(__MODULE__)
  end

  def request(model, _messages, settings) do
    ScriptedDispatcher.text(capture(model, settings))
  end

  def request_stream(model, _messages, settings) do
    {:ok, [{:text_delta, capture(model, settings)}, {:finish, "stop"}]}
  end

  defdelegate count_tokens(messages), to: ScriptedDispatcher

  defp capture(model, settings) do
    {owner, text} = Nous.CallerLookup.lookup(@key)
    send(owner, {:model_request, model, settings})
    text
  end
end
