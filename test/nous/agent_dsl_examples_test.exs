defmodule Nous.AgentDSLExamplesTest do
  use ExUnit.Case, async: false

  alias Nous.Memory.Store.ETS

  @dir Path.expand("../../examples/agent_dsl", __DIR__)
  @moduletag :capture_log

  setup_all do
    Code.require_file("offline.exs", @dir)
    Code.require_file("support_fixture.exs", @dir)
    :ok
  end

  defp example(file) do
    {result, _} = Code.eval_file(file, @dir)
    result
  end

  test "standup, calculator and reviewer scripts run offline via the public API" do
    assert example("01_standup.exs").output =~ "What did you ship"
    trip = example("02_trip_calculator.exs")
    assert trip.output == "26.2 miles"
    assert trip.usage.tool_calls == 1
    review = example("03_changelog_reviewer.exs")
    assert review.usage.tool_calls == 1

    assert Enum.any?(
             review.all_messages,
             &(&1.role == :tool and inspect(&1.content) =~ "Unreleased")
           )
  end

  test "support definitions select the same tools and recall a preference in a new session" do
    first = example("04_support_triage.exs")
    store = first.deps.memory_config.store_state
    principal = %{user_id: "sam", tenant_id: "acme"}

    for file <- ["support.json", "support.yml"] do
      agent = apply(NousExamples.Support, :load!, [Path.join(@dir, file)])
      result = apply(NousExamples.Support, :run, [agent, principal, store])
      assert result.output == first.output

      tools =
        for %{role: :tool} = msg <- result.all_messages, into: %{}, do: {msg.name, msg.content}

      assert inspect(tools["recall"]) =~ "Preferred language: Spanish"
      assert inspect(tools["helpdesk__get_ticket"]) =~ "reset my password"
      assert inspect(tools["docs__fetch"]) =~ "sign-in page"
      assert Nous.Permissions.blocked?(agent.permissions, "remember")
      assert Nous.Permissions.blocked?(agent.permissions, "forget")
      assert {:ok, [%{content: "Preferred language: Spanish"}]} = ETS.list(store, [])
    end
  end
end
