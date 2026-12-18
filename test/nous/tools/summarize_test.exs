defmodule Nous.Tools.SummarizeTest do
  use ExUnit.Case, async: true

  alias Nous.RunContext
  alias Nous.Test.ScriptedDispatcher, as: Script
  alias Nous.Tools.Summarize

  @moduletag :capture_log

  test "short content does not consume a model request" do
    parent = self()

    Script.install(fn _ ->
      send(parent, :requested)
      "Unexpected summary"
    end)

    text = String.duplicate("ä", 49)

    assert %{summary: ^text, key_points: [^text], relevance_score: 1.0} =
             Summarize.summarize(RunContext.new(%{}), %{"text" => text})

    refute_received :requested
  end

  test "sends bounded source text and focus, parses points and clamps relevance" do
    parent = self()

    Script.install(fn messages ->
      send(parent, {:prompt, Script.user_text(messages)})
      "SUMMARY: Cooling reduces load.\nKEY POINTS:\nCooler air\n- Lower load\nRELEVANCE: 1.2"
    end)

    text = String.duplicate("é", 15_000) <> "excluded tail"
    args = %{"text" => text, "focus" => "power draw", "max_points" => 2}
    ctx = RunContext.new(%{summary_model: "openai:scripted"})

    assert Summarize.summarize(ctx, args) == %{
             summary: "Cooling reduces load.",
             key_points: ["Cooler air", "Lower load"],
             relevance_score: 1.0
           }

    assert_received {:prompt, prompt}
    assert prompt =~ "power draw"
    assert prompt =~ "2 key points"
    assert prompt =~ "é\n\n[...truncated]"
    refute prompt =~ "excluded tail"
  end

  test "on provider failure the summary and first point are independently bounded" do
    Script.install([Script.model_error("overloaded")])
    text = String.duplicate("x", 600)
    result = Summarize.summarize(RunContext.new(%{}), %{"text" => text})
    assert result.summary == String.duplicate("x", 500)
    assert result.key_points == [String.duplicate("x", 200)]
    assert result.relevance_score == 0.5
  end
end
