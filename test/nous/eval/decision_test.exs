defmodule Nous.Eval.DecisionTest do
  use ExUnit.Case, async: true

  alias Nous.DecisionModel.Answer
  alias Nous.Eval.Decision
  alias Nous.Eval.Decision.Policy
  alias Nous.Test.FakeDecisionBackend, as: Fake

  @question [
    issue: [
      type: :choice,
      instructions: "private rubric",
      criteria: [invoice: "copy", duplicate: "twice"]
    ]
  ]
  @example %{id: "t1", state: %{"text" => "sensitive ticket"}, expected: :support}
  @routes %{invoice: :billing, duplicate: :support}

  defp rule(opts \\ []),
    do: Policy.new(:issue, Keyword.merge([routes: @routes, threshold: 0.8], opts))

  defp record(cases, answer \\ 0.8, opts \\ []) do
    model = Fake.model(fn _ -> answer end, test_pid: self(), api_key: "private key")
    {:ok, recording} = Decision.record(cases, model, @question, opts)
    recording
  end

  @tag :tmp_dir
  test "save only inert observations; change team and cutoff with no new calls", %{tmp_dir: dir} do
    recording = record([@example])
    assert_received {:decision_state, %{"text" => "sensitive ticket"}}
    path = Path.join(dir, "decisions.json")
    assert :ok = Decision.save(recording, path)
    refute File.read!(path) =~ ~r/sensitive ticket|private key|private rubric|:script/
    assert {:ok, ^recording} = Decision.load(path)

    assert {:ok, [%{action: "support", score: 0.8}]} = Decision.replay(recording, rule())
    move = rule(routes: %{@routes | duplicate: :billing}, version: "billing-v2")

    assert {:ok, report} =
             Decision.compare(recording, recording, baseline: rule(), candidate: move)

    assert report.changed_actions == 1
    assert report.same_label_changes == 1
    assert report.candidate.wrong == 1
    assert report.baseline.wrong == 0
    assert report.gate.status == :preview

    assert {:ok, [%{reason: :below_threshold, action: nil}]} =
             Decision.replay(recording, rule(operator: :gt))

    assert {:ok, [%{reason: :policy_review}]} =
             Decision.replay(recording, rule(routes: %{@routes | duplicate: :review}))

    refute_received {:decision_state, _}
  end

  test "a live answer and a recorded answer take the same route including the exact boundary" do
    model = Fake.model(fn _ -> 0.8 end)
    reply = Nous.decide(model, @example.state, @question)
    run = record([@example])

    for {operator, action} <- [gt: nil, gte: "support"] do
      policy = rule(operator: operator)
      assert {:ok, %{action: ^action} = live} = Policy.decide(policy, reply)
      assert {:ok, [offline]} = Decision.replay(run, policy)
      assert Map.delete(offline, :id) == live
    end

    assert {:ok, [%{score: margin, action: nil}]} = Decision.replay(run, rule(signal: :margin))
    assert_in_delta margin, 0.6, 1.0e-9

    assert {:error, {:not_replayable, :confidence}} =
             Decision.replay(run, rule(signal: :confidence))

    assert {:error, {:not_replayable, "team"}} =
             Decision.replay(run, Policy.new(:team, threshold: 0))

    assert {:error, {:not_replayable, :missing_route}} =
             Decision.replay(run, rule(routes: %{invoice: :billing}))
  end

  @tag :tmp_dir
  test "an inconsistent backend choice fails only its own case, including on replay", %{
    tmp_dir: dir
  } do
    bad = %Answer{
      type: :choice,
      choice: :invoice,
      probabilities: [invoice: 0.04, duplicate: 0.96]
    }

    model =
      Fake.model(fn
        "bad" -> %{issue: bad}
        "good" -> 0.96
      end)

    policy = rule(threshold: 0.9)

    assert {:ok, %{reason: :failure, failure: "invalid_response", action: nil} = failure} =
             Policy.decide(policy, Nous.decide(model, "bad", @question))

    cases = [%{id: "t1", state: "bad"}, %{id: "t2", state: "good"}]

    meter = fn id, _ ->
      [%{cost_nusd: if(id == "t1", do: 11, else: 7), price_source: "ledger"}]
    end

    assert {:ok, run} = Decision.record(cases, model, @question, meter: meter)
    path = Path.join(dir, "mixed.json")
    :ok = Decision.save(run, path)
    assert {:ok, saved} = Decision.load(path)
    assert {:ok, [failed, %{id: "t2", action: "support"}]} = Decision.replay(saved, policy)
    assert failed == Map.put(failure, :id, "t1")
    assert {:ok, report} = Decision.compare(saved, saved, baseline: policy)
    assert %{attempts: 2, cost_nusd: 18, failures: 1, reviews: 1} = report.candidate
  end

  test "a custom backend cannot automate a malformed distribution or confidence" do
    answer = %Answer{
      type: :choice,
      choice: :invoice,
      probabilities: [invoice: 0.95, duplicate: 0.05]
    }

    for invalid <- [
          %{answer | probabilities: [invoice: 0.6, invoice: 0.4]},
          %{answer | probabilities: [invoice: 0.8, duplicate: 0.1]},
          %{answer | confidence: 1.1},
          %{answer | choice: nil}
        ] do
      model = Fake.model(fn _ -> %{issue: invalid} end)

      assert {:ok, %{failure: "invalid_response", action: nil}} =
               Policy.decide(rule(), Nous.decide(model, @example.state, @question))

      assert {:ok, run} = Decision.record([@example], model, @question)
      assert {:ok, [%{failure: "invalid_response", action: nil}]} = Decision.replay(run, rule())
    end
  end

  @tag :tmp_dir
  test "reported confidence and winning probability stay distinct live and after reload", %{
    tmp_dir: dir
  } do
    model =
      Fake.model(fn confidence ->
        probabilities =
          if confidence == 0,
            do: [invoice: 0.5, duplicate: 0.5],
            else: [invoice: 0.05, duplicate: 0.95]

        %{
          issue: %Answer{
            type: :choice,
            choice: :duplicate,
            probabilities: probabilities,
            confidence: confidence
          }
        }
      end)

    cases = [
      %{id: "1", state: 0.93, expected: :support},
      %{id: "10", state: 0.80, expected: :sales},
      %{id: "11", state: 0.0, expected: :billing}
    ]

    assert {:ok, run} = Decision.record(cases, model, @question)
    path = Path.join(dir, "signals.json")
    :ok = Decision.save(run, path)
    assert {:ok, saved} = Decision.load(path)

    for {policy, actions} <- [
          {rule(threshold: 0.94), ["support", "support", nil]},
          {rule(signal: :confidence, threshold: 0.94), [nil, nil, nil]},
          {rule(signal: :confidence, threshold: 0), ["support", "support", "support"]}
        ] do
      assert {:ok, outcomes} = Decision.replay(saved, policy)
      assert Enum.map(outcomes, & &1.action) == actions

      for {input, outcome} <- Enum.zip(cases, outcomes) do
        assert {:ok, live} = Policy.decide(policy, Nous.decide(model, input.state, @question))
        assert Map.delete(outcome, :id) == live
      end
    end

    routes = %{@routes | duplicate: :billing}
    strict = rule(signal: :confidence, routes: routes, operator: :gt)
    inclusive = rule(signal: :confidence, routes: routes, operator: :gte)
    live = Nous.decide(model, 0.8, @question)
    assert {:ok, %{action: nil}} = Policy.decide(strict, live)
    assert {:ok, %{action: "billing"}} = Policy.decide(inclusive, live)
    assert {:ok, report} = Decision.compare(saved, saved, baseline: strict, candidate: inclusive)
    assert %{changed_actions: 1, left_review: 1, changed_labels: 0} = report

    assert [
             _,
             %{
               id: "10",
               expected: ["sales"],
               baseline: %{action: nil},
               candidate: %{score: 0.8, action: "billing", correct: false}
             },
             %{candidate: %{score: zero}}
           ] = report.cases

    assert zero == 0
  end

  test "pair by immutable source, even with a different rendering and reversed order" do
    cases = [@example, %{id: "t2", state: "new", expected: [:billing, :support]}]

    model =
      Fake.model(fn
        %{"body" => _} -> 0.3
        _ -> 0.8
      end)

    assert {:ok, old} = Decision.record(cases, model, @question)

    assert {:ok, new} =
             Decision.record(Enum.reverse(cases), model, @question, render: &%{"body" => &1})

    by_id = Map.new(new["cases"], &{&1["id"], &1})

    for original <- old["cases"] do
      presented = Map.fetch!(by_id, original["id"])
      assert original["revision"] == presented["revision"]
      refute original["rendered"] == presented["rendered"]
    end

    assert {:ok, report} = Decision.compare(old, new, baseline: rule(threshold: 0.6))

    assert [%{id: "t1", candidate: %{correct: false}}, %{id: "t2", candidate: %{correct: true}}] =
             report.cases

    assert report.candidate.wrong_per_case == 0.5
    assert report.changed_labels == 2

    [a, _] = new["cases"]

    assert {:error, {:unpaired, %{duplicate: ["t2"], missing: ["t1"]}}} =
             Decision.compare(old, %{new | "cases" => [a, a]}, baseline: rule())

    edited = put_in(cases, [Access.at(1), :state], "edited")
    assert {:ok, changed} = Decision.record(edited, model, @question)
    assert {:error, {:case_changed, "t2"}} = Decision.compare(old, changed, baseline: rule())

    for {key, value} <- [{"expected", nil}, {"split", "holdout"}, {"group", "different"}] do
      changed = put_in(new, ["cases", Access.at(0), key], value)
      assert {:error, {:case_changed, "t2"}} = Decision.compare(old, changed, baseline: rule())
    end
  end

  test "IDs and group splits are checked before the first call" do
    model = Fake.model(fn _ -> 0.8 end, test_pid: self())

    assert {:error, {:duplicate_ids, ["t1"]}} =
             Decision.record([@example, @example], model, @question)

    cases = [
      %{id: "a", state: "x", split: :tune, group: "same"},
      %{id: "b", state: "y", split: :holdout, group: "same"}
    ]

    assert {:error, {:group_crosses_splits, "same"}} = Decision.record(cases, model, @question)
    assert {:error, :invalid_case} = Decision.record([@example, %{id: "bad"}], model, @question)

    assert {:error, :expected_one_choice_question} =
             Decision.record([@example], model, check: [type: :noul])

    refute_received {:decision_state, _}
  end

  test "label-free preview counts movement and a known overload, not correctness" do
    # 8 enter review, 1 leaves, 3 change automatic team; 4 remain under review.
    cases = for id <- 1..24, do: %{id: to_string(id), state: id}

    run = fn script ->
      {:ok, run} = Decision.record(cases, Fake.model(script), @question)
      run
    end

    a = run.(fn i -> if i in 9..13, do: 0.6, else: 0.99 end)

    b =
      run.(fn
        i when i in 1..8 or i in 10..13 -> 0.6
        i when i in 14..16 -> 0.01
        _ -> 0.99
      end)

    assert {:ok, report} = Decision.compare(a, b, baseline: rule(), max_reviews: 10)
    assert report.changed_actions == 12
    assert report.entered_review == 8 and report.left_review == 1
    assert report.baseline.reviews == 5 and report.candidate.reviews == 12
    assert report.gate.status == :reject and :reviews in report.gate.breaches
    assert :missing_labels in report.gate.insufficient
    assert is_nil(report.candidate.wrong) and is_nil(report.candidate.wrong_per_case)
    assert is_nil(report.candidate.automatic_error_rate)
  end

  test "a timeout then a paid malformed response counts twice but needs one review" do
    meter = fn "t1", {:error, _} ->
      [%{failure: :timeout}, %{cost_nusd: 42, price_source: "provider"}]
    end

    run = record([@example], {:error, :invalid_response}, meter: meter)
    assert {:ok, report} = Decision.compare(run, run, baseline: rule(), max_cost_nusd: 40)

    assert %{attempts: 2, failures: 1, reviews: 1, cost_nusd: nil, known_cost_nusd: 42} =
             report.candidate

    assert [%{candidate: %{failure: "invalid_response", reason: :failure, action: nil}}] =
             report.cases

    assert :cost in report.gate.breaches
    assert :unknown_cost in report.gate.insufficient
    assert :no_automatic_cases in report.gate.insufficient
    refute JSON.encode!(report) =~ "scripted failure"
  end

  test "calibration ignores holdout and cannot move fixed reviews or separate tied scores" do
    tune = %{id: "a", state: "a", split: :tune, expected: "support"}
    holdout = %{tune | id: "test", split: :holdout, expected: "billing"}
    run = record([tune, holdout])

    assert {:ok, %{best: %{automatic: 1, wrong: 0, threshold: 0.8}}} =
             Decision.calibrate(run, rule(operator: :gt), max_reviews: 0, max_wrong: 0)

    assert {:error, :select_a_split} = Decision.compare(run, run, baseline: rule())

    assert {:ok, %{candidate: %{wrong: 1}}} =
             Decision.compare(run, run, baseline: rule(), split: :holdout)

    assert {:error, :no_tune_cases} =
             Decision.calibrate(record([holdout]), rule(), max_reviews: 1, max_wrong: 1)

    tied = record([tune, %{holdout | split: :tune}])

    assert {:ok, %{feasible: false, min_wrong_at_capacity: 1, min_reviews_at_error_limit: 2}} =
             Decision.calibrate(tied, rule(), max_reviews: 1, max_wrong: 0)

    assert {:ok, %{feasible: false, min_wrong_at_capacity: nil}} =
             Decision.calibrate(run, rule(routes: %{@routes | duplicate: :review}),
               max_reviews: 0,
               max_wrong: 0
             )
  end

  test "release requires covered independent holdout, defined risk and enough evidence" do
    cases =
      for i <- 1..299,
          do: %{
            id: to_string(i),
            state: "s#{i}",
            expected: "support",
            split: :holdout,
            coverage: :full
          }

    run = record(cases)
    opts = [baseline: rule(), max_error_rate: 0.01, max_reviews: 0]

    assert {:ok, %{gate: %{status: :pass}, candidate: %{upper_error_95: upper}}} =
             Decision.compare(run, run, opts)

    assert upper < 0.01
    small = Map.update!(run, "cases", &Enum.take(&1, 23))
    assert {:ok, report} = Decision.compare(small, small, opts)
    assert report.gate.status == :insufficient_evidence
    assert report.gate.insufficient == [:sample_size]
    assert_in_delta report.candidate.upper_error_95, 0.122, 0.001
    unknown = put_in(run, ["cases", Access.at(0), "coverage"], "unknown")

    assert {:ok, %{gate: %{insufficient: [:input_coverage]}}} =
             Decision.compare(run, unknown, opts)

    related = put_in(run, ["cases", Access.at(0), "group"], "2")

    assert {:ok, %{gate: %{insufficient: [:repeated_group]}}} =
             Decision.compare(related, related, opts)

    assert {:ok, report} =
             Decision.compare(run, run, baseline: rule(threshold: 1), max_error_rate: 1)

    assert report.gate.status == :insufficient_evidence
    assert is_nil(report.candidate.by_expected["support"].automatic_error_rate)
  end

  @tag :tmp_dir
  test "placeholders are not source, rendering or rubric fingerprints", %{tmp_dir: dir} do
    path = Path.join(dir, "record.json")
    original = record([@example])

    for {location, value, reason} <- [
          {["rubric"], "v1", :invalid_header},
          {["cases", Access.at(0), "revision"], "sha256:123", {:invalid_observation, 1}},
          {["cases", Access.at(0), "rendered"], "sha256:" <> String.duplicate("G", 64),
           {:invalid_observation, 1}}
        ] do
      malformed = put_in(original, location, value)
      File.write!(path, JSON.encode!(malformed))
      assert {:error, ^reason} = Decision.load(path)
      assert {:error, ^reason} = Decision.compare(original, malformed, baseline: rule())
    end
  end

  @tag :tmp_dir
  test "malformed or executable-looking records are rejected as data", %{tmp_dir: dir} do
    path = Path.join(dir, "record.json")
    run = record([@example])

    for {key, value} <- [
          {"choice", "invoice"},
          {"probabilities", [0.0, 0.2]},
          {"probabilities", ["bad", 1]},
          {"callback", "System.cmd"}
        ] do
      bad = put_in(run, ["cases", Access.at(0), key], value)
      File.write!(path, JSON.encode!(bad))
      assert {:error, {:invalid_observation, 1}} = Decision.load(path)
    end

    File.write!(path, String.replace_prefix(JSON.encode!(run), "{", ~s({"question":"team",)))
    assert {:error, _} = Decision.load(path)
    File.write!(path, JSON.encode!(run) <> "false")
    assert {:error, _} = Decision.load(path)
  end
end
