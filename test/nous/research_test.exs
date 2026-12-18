defmodule Nous.ResearchTest do
  use ExUnit.Case, async: true

  alias Nous.Research
  alias Nous.Research.{Finding, Report}
  alias Nous.Test.ScriptedDispatcher, as: Script

  @moduletag :capture_log
  @url "https://example.test/guide"

  def search(ctx, %{"query" => query}) do
    send(ctx.deps.owner, {:searched, query})
    "Supervisors restart workers. Source: #{@url}"
  end

  defp options do
    [search_tool: &__MODULE__.search/2, deps: %{owner: self()}, notify_pid: self()]
  end

  test "a search result becomes a cited claim and report with progress notifications" do
    parent = self()

    Script.install(fn messages ->
      case Script.user_text(messages) do
        "You are a research planner." <> _ ->
          "1. What restarts workers?"

        "Research this question: What restarts workers?" ->
          case Script.tool_results(messages) do
            [] ->
              {:tool_calls, [{"search", %{"query" => "OTP supervisors"}}]}

            [source] ->
              [claim, url] = String.split(source, " Source: ")

              {:tool_calls,
               [
                 {"add_finding",
                  %{
                    "claim" => claim,
                    "source_url" => url,
                    "source_title" => "OTP guide",
                    "confidence" => 0.9
                  }}
               ]}

            [_, _] ->
              "Recorded."
          end

        "Analyze these research findings" <> _ = prompt ->
          send(parent, {:synthesis, prompt})
          "CLAIMS:\n- Workers can be restarted (confidence: 0.9) [sources: 1]"

        "Write a comprehensive research report" <> _ = prompt ->
          send(parent, {:report, prompt})
          "# Supervision\nWorkers can be restarted [1]."
      end
    end)

    assert {:ok, %Report{} = report} = Research.run("How does OTP recover?", options())
    assert_received {:searched, "OTP supervisors"}
    assert_received {:synthesis, synthesis}
    assert synthesis =~ "Supervisors restart workers. [Source: #{@url}]"
    assert_received {:report, prompt}
    assert prompt =~ "Workers can be restarted [1]"
    assert prompt =~ "[1] OTP guide - #{@url}"
    assert report.title == "Supervision"
    assert report.content =~ "Workers can be restarted [1]."
    assert report.iterations == 1
    assert report.sources == [%{title: "OTP guide", url: @url}]

    assert [%Finding{search_query: "What restarts workers?", confidence: 0.9, source_url: @url}] =
             report.findings

    assert_received {:research_finding, %{query: "What restarts workers?"}}
    assert_received {:research_progress, %{phase: :synthesizing, findings: 1}}
    assert_received {:research_progress, %{phase: :reporting, iteration: 1}}
  end

  test "a rejected plan prevents searches and report generation" do
    Script.install(["1. Is this in scope?"])
    reject = fn %{steps: [%{query: "Is this in scope?"}]} -> :reject end
    opts = Keyword.put(options(), :on_plan_ready, reject)
    assert {:error, :plan_rejected} = Research.run("Review scope", opts)
    refute_received {:research_finding, _}
    refute_received {:research_progress, %{phase: :reporting}}
  end

  test "the coordinator propagates a reporter failure after a sequential search" do
    failure = Script.model_error("reporter unavailable")

    Script.install([
      "1. Any previous work?",
      {:tool_calls, [{"search", %{"query" => "history"}}]},
      "No findings to record.",
      failure
    ])

    assert Research.run("Check history", Keyword.put(options(), :strategy, :sequential)) ==
             failure

    assert_received {:searched, "history"}
    assert_received {:research_progress, %{phase: :reporting}}
  end
end
