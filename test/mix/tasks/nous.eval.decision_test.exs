defmodule Mix.Tasks.Nous.Eval.DecisionTest do
  use ExUnit.Case, async: false

  alias Mix.Tasks.Nous.Eval.Decision, as: Command
  alias Nous.DecisionModel.Answer
  alias Nous.Eval.Decision
  alias Nous.Eval.Decision.{Demo, Policy}
  alias Nous.Test.FakeDecisionBackend, as: Fake

  @team [team: [type: :choice, criteria: [billing: "Payments", support: "Help"]]]

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)
    :ok
  end

  test "offline preview explains how the same choice can turn into a review" do
    assert :ok = Command.run(["--demo"])
    assert_received {:mix_shell, :info, [text]}
    assert text =~ "3 actions changed (2 with the same label)"
    assert text =~ "double-charge"
    assert text =~ "below_threshold"
    assert text =~ "Gate: preview"
  end

  @tag :tmp_dir
  test "file comparison and same-file replay produce machine-readable actions", %{tmp_dir: dir} do
    {old, new} = Demo.recordings()
    a = Path.join(dir, "a.json")
    b = Path.join(dir, "b.json")
    :ok = Decision.save(old, a)
    :ok = Decision.save(new, b)
    assert :ok = Command.run([a, b, "--format", "json"])
    assert_received {:mix_shell, :info, [json]}
    assert %{"changed_actions" => 3, "candidate" => %{"wrong" => 0}} = JSON.decode!(json)

    assert :ok =
             Command.run([
               b,
               "--threshold",
               "0.8",
               "--baseline-operator",
               "gt",
               "--operator",
               "gte",
               "--format",
               "json"
             ])

    assert_received {:mix_shell, :info, [json]}

    assert %{"changed_actions" => 1, "changed_labels" => 0, "candidate" => %{"wrong" => 1}} =
             JSON.decode!(json)
  end

  @tag :tmp_dir
  test "a duplicate cannot hide the missing ID from a two-file comparison", %{tmp_dir: dir} do
    {old, new} = Demo.recordings()
    a = Path.join(dir, "before.json")
    b = Path.join(dir, "after.json")
    :ok = Decision.save(old, a)
    [first, _missing | rest] = new["cases"]
    File.write!(b, JSON.encode!(%{new | "cases" => [first, first | rest]}))

    assert {:error, {:duplicate_ids, ["double-charge"]}} = Decision.load(b)
    assert catch_exit(Command.run([a, b])) == {:shutdown, 2}
    assert_received {:mix_shell, :error, [message]}
    assert message =~ ~s(duplicate: ["double-charge"])
    assert message =~ ~s(missing: ["invoice-copy"])
    refute_received {:mix_shell, :info, _}

    extra = %{first | "id" => "extra-ticket"}
    :ok = Decision.save(%{new | "cases" => [extra | new["cases"]]}, b)
    assert catch_exit(Command.run([a, b])) == {:shutdown, 2}
    assert_received {:mix_shell, :error, [message]}
    assert message =~ ~s(extra: ["extra-ticket"])
  end

  @tag :tmp_dir
  test "strict confidence above 0.90 exposes the extra unlabelled workload", %{tmp_dir: dir} do
    cases = for i <- 1..24, do: %{id: to_string(i), state: i}

    files =
      for side <- [:before, :after] do
        model =
          Fake.model(fn i ->
            review = if side == :before, do: i in 9..13, else: i in 1..8 or i in 10..13
            moved = side == :after and i in 14..16

            answer = %Answer{
              type: :choice,
              choice: if(moved, do: :support, else: :billing),
              probabilities:
                if(moved,
                  do: [billing: 0.01, support: 0.99],
                  else: [billing: 0.99, support: 0.01]
                ),
              confidence: if(review, do: 0.90, else: 0.98)
            }

            %{team: answer}
          end)

        {:ok, run} = Decision.record(cases, model, @team)
        path = Path.join(dir, "#{side}.json")
        :ok = Decision.save(run, path)
        path
      end

    args =
      ~w(--signal confidence --baseline-threshold 0.9 --baseline-operator gt --threshold 0.9 --operator gt --max-reviews 10 --format json)

    assert catch_exit(Command.run(files ++ args)) == {:shutdown, 1}
    assert_received {:mix_shell, :info, [json]}

    assert %{
             "changed_actions" => 12,
             "entered_review" => 8,
             "left_review" => 1,
             "baseline" => %{"reviews" => 5, "wrong" => nil},
             "candidate" => %{"reviews" => 12, "wrong" => nil, "automatic_error_rate" => nil},
             "gate" => %{"status" => "reject", "breaches" => ["reviews"]}
           } = JSON.decode!(json)
  end

  @tag :tmp_dir
  test "historical p95 gates the candidate, including equality", %{tmp_dir: dir} do
    cases =
      for i <- 1..20,
          do: %{id: to_string(i), state: i, split: :holdout, coverage: :full, expected: :support}

    {:ok, run} = Decision.record(cases, Fake.model(fn _ -> 0.99 end), @team)

    timed = fn step ->
      Map.update!(run, "cases", fn rows ->
        Enum.with_index(rows, fn row, i -> %{row | "duration_us" => (20 - i) * step} end)
      end)
    end

    old = timed.(100)
    new = timed.(1000)
    a = Path.join(dir, "fast.json")
    b = Path.join(dir, "slow.json")
    :ok = Decision.save(old, a)
    :ok = Decision.save(new, b)
    policy = Policy.new(:team, threshold: 0.9, operator: :gt)

    for {limit, status, breaches} <- [{19_000, :pass, []}, {18_999, :reject, [:latency]}] do
      assert {:ok, report} =
               Decision.compare(old, new,
                 baseline: policy,
                 max_p95_us: limit,
                 max_error_rate: 0.2
               )

      assert report.candidate.p95_us == 19_000
      assert %{status: ^status, breaches: ^breaches} = report.gate

      args = [
        a,
        b,
        "--max-error-rate",
        "0.2",
        "--max-p95-us",
        to_string(limit),
        "--format",
        "json"
      ]

      if status == :pass do
        assert :ok = Command.run(args)
      else
        assert catch_exit(Command.run(args)) == {:shutdown, 1}
      end

      assert_received {:mix_shell, :info, [json]}
      output = JSON.decode!(json)
      assert output["candidate"]["p95_us"] == 19_000
      assert output["gate"]["status"] == to_string(status)
      assert output["gate"]["breaches"] == Enum.map(breaches, &to_string/1)
    end
  end

  test "capacity and unsupported release checks have different exit codes" do
    assert catch_exit(Command.run(~w(--demo --max-reviews 1 --format json))) == {:shutdown, 1}
    assert_received {:mix_shell, :info, [json]}
    assert %{"gate" => %{"status" => "reject", "breaches" => ["reviews"]}} = JSON.decode!(json)
    assert catch_exit(Command.run(~w(--demo --max-reviews 2))) == {:shutdown, 2}
    assert_received {:mix_shell, :info, [text]}
    assert text =~ "not_holdout"
  end

  test "search shows capacity limits without changing the chosen cutoff" do
    assert :ok = Command.run(~w(--demo --calibrate --max-reviews 2 --max-wrong 0 --format json))
    assert_received {:mix_shell, :info, [json]}

    assert %{"best" => %{"automatic" => 4, "operator" => "gte", "threshold" => 0.96}} =
             JSON.decode!(json)

    assert catch_exit(Command.run(~w(--demo --calibrate --max-reviews 1 --max-wrong 0))) ==
             {:shutdown, 1}

    assert_received {:mix_shell, :info, [text]}
    assert text =~ "No feasible cutoff"
    assert text =~ "Fewest wrong at capacity: 1"
  end

  test "help works after boolean switches, and bad arguments fail with status 2" do
    assert :ok = Command.run(~w(--demo --calibrate --help))
    assert_received {:mix_shell, :info, [text]}
    assert text =~ "--baseline-threshold"

    for argv <- [
          [],
          ~w(--demo --calibrate),
          ~w(--demo --max-wrong -1),
          ~w(--demo --signal guess),
          ~w(--demo --threshold 1.3),
          ~w(--demo file.json)
        ] do
      assert catch_exit(Command.run(argv)) == {:shutdown, 2}
      assert_received {:mix_shell, :error, [_]}
    end
  end
end
