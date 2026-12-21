defmodule Nous.Eval.Decision do
  @moduledoc """
  Decision Check: compare application actions on paired observations, without
  an agent. `record/4` is the only operation here that calls a model. Try
  `mix nous.eval.decision --demo` with no provider or credentials.

      alias Nous.Eval.Decision
      alias Nous.Eval.Decision.Policy

      cases = [%{id: "t1", state: %{"ticket" => "Charged twice"}, expected: "support"}]
      questions = [issue: [type: :choice, instructions: "What was reported?",
                           criteria: [duplicate: "Charged twice", other: "Other"]]]
      {:ok, run} = Decision.record(cases, model, questions)
      old = Policy.new(:issue, threshold: 0.8, routes: %{duplicate: :billing, other: :review})
      new = Policy.new(:issue, threshold: 0.8, routes: %{duplicate: :support, other: :review})
      {:ok, report} = Decision.compare(run, run, baseline: old, candidate: new)
      IO.puts(Decision.render(report))

  Changing the question, rendering, model or examples requires **new answers**.
  Changing the rule only needs replay. For a drop-in comparison, pass two
  recordings with the same rule. When changing both, compare each compatible
  rule against each recording to separate the two effects.
  """

  alias Nous.DecisionModel
  alias Nous.Eval.Decision.{Calibration, Policy, Recording, Report}

  @limits [:max_reviews, :max_wrong, :max_error_rate, :max_p95_us, :max_cost_nusd]
  @typedoc "A JSON-compatible decision recording with string keys, as returned by `record/4` or `load/1`."
  @type recording :: %{required(String.t()) => term()}
  @type result :: {:ok, map()} | {:error, term()}

  @doc """
  Record one `:choice` question per independent case, in order, with no
  retries. Each case is an atom-keyed map with `:id` (unique string) and
  `:state` (JSON data). Optional fields:

    * `:expected` — one acceptable final action or a list of alternatives.
      Omit for a workload-only preview. Never sent to the model.
    * `:split` — `:preview` (default), `:tune` or `:holdout`. Related cases
      should share a `:group` (defaults to the ID); groups cannot cross splits.
    * `:coverage` — `:unknown` (default), `:truncated` or `:full`. Use `:full`
      only when independently verified. A byte estimate is not verification.

  Options: `:timeout` in milliseconds, `:render` (a function of the original
  state), `:deployment` (non-secret version or weights identifier), `:meter`
  (a function of case ID and backend reply returning a nonempty list of
  attempt maps, final attempt last). Optional meter fields: `:input_tokens`,
  `:output_tokens`, `:cached_tokens`, `:served_model`, `:failure`, `:cost_nusd`
  (integer billionths of a US dollar) and `:price_source` (required with cost).
  Without a meter each classifier call counts as one attempt with unknown cost.
  Provide the actual ledger if a gateway retries or charges for failed calls.

  Does not save by default. Even without text, labels, IDs and hashes of
  low-entropy inputs may be sensitive. Use opaque IDs and protect recordings.
  """
  @spec record([map()], DecisionModel.t(), DecisionModel.Question.input(), keyword()) :: result()
  defdelegate record(cases, model, questions, opts \\ []), to: Recording

  @doc "Save a validated `nous.decision/1` JSON recording (64 MiB maximum)."
  @spec save(recording(), Path.t()) :: :ok | {:error, term()}
  defdelegate save(recording, path), to: Recording

  @doc "Load inert JSON. No application modules, model credentials or original inputs are needed."
  @spec load(Path.t()) :: result()
  defdelegate load(path), to: Recording

  @doc "Apply the same rule as `Policy.decide/2` to each saved answer, without inference."
  @spec replay(recording(), Policy.t()) :: {:ok, [map()]} | {:error, term()}
  def replay(recording, policy) do
    with :ok <- Recording.validate(recording), :ok <- supports(recording, policy) do
      map_rows(recording["cases"], fn row ->
        with {:ok, outcome} <- Policy.replay(policy, row),
             do: {:ok, Map.put(outcome, :id, row["id"])}
      end)
    end
  end

  @doc """
  Compare two recordings by case ID, revision, expected actions, split and group.
  `:baseline` is a `Policy`; `:candidate` defaults to the same policy. Select
  a `:split` when comparing recordings containing more than one split.

  No limits means `:preview`. Supply any of `:max_reviews`, `:max_wrong`,
  `:max_p95_us`, `:max_cost_nusd` and `:max_error_rate` to check the candidate.
  A known breach is `:reject`. A pass requires a predeclared error-rate target,
  labelled, fully covered holdout cases, distinct groups, no failures and a
  one-sided 95% exact upper error bound at or below the target. Otherwise the
  result is `:insufficient_evidence`. Sampling and independence remain the
  caller's responsibility. Cost and latency describe the original attempts.
  """
  @spec compare(recording(), recording(), keyword()) :: result()
  def compare(left, right, opts) do
    opts = Keyword.validate!(opts, [:baseline, :candidate, :split | @limits])
    baseline = Keyword.fetch!(opts, :baseline)
    candidate = Keyword.get(opts, :candidate, baseline)
    limits = Keyword.take(opts, @limits)

    with :ok <- check_limits(limits),
         {:ok, pairs} <- Recording.pair(left, right),
         :ok <- supports(left, baseline),
         :ok <- supports(right, candidate),
         :ok <- compatible_actions(left, right, baseline, candidate),
         {:ok, selected} <- select_split(pairs, opts[:split]),
         {:ok, rows} <- map_rows(selected, &compare_pair(&1, baseline, candidate)) do
      {:ok, Report.build(left, right, baseline, candidate, rows, limits)}
    end
  end

  @doc """
  Enumerate attainable cutoffs on the `:tune` split only, keeping ties together.
  Require both `:max_reviews` and `:max_wrong` counts. Returns the highest
  coverage feasible point (with at least one automatic case), or `best: nil`
  and the limiting counts. The frontier is descriptive, not a release gate.
  The input rule fixes the signal and routes, not the cutoff.
  """
  @spec calibrate(recording(), Policy.t(), keyword()) :: result()
  def calibrate(recording, policy, opts) do
    opts = Keyword.validate!(opts, [:max_reviews, :max_wrong])
    reviews = Keyword.fetch!(opts, :max_reviews)
    wrong = Keyword.fetch!(opts, :max_wrong)
    all_routes = %{policy | threshold: 0, operator: :gte}

    with :ok <- check_limits(opts),
         :ok <- Recording.validate(recording),
         :ok <- supports(recording, policy),
         [_ | _] = tune <- Enum.filter(recording["cases"], &(&1["split"] == "tune")),
         {:ok, rows} <- map_rows(tune, &calibration_row(&1, all_routes)),
         {:ok, sweep} <- Calibration.sweep(rows, reviews, wrong) do
      {:ok,
       Map.merge(sweep, %{signal: policy.signal, question: policy.question, limits: Map.new(opts)})}
    else
      [] -> {:error, :no_tune_cases}
      {:error, _} = error -> error
    end
  end

  @doc "Render a comparison or calibration as plain text. For JSON use `JSON.encode!/1` on the report."
  @spec render(map()) :: String.t()
  defdelegate render(report), to: Report

  defp check_limits(limits) do
    case Enum.find(limits, fn
           {:max_error_rate, r} -> not (is_number(r) and r >= 0 and r <= 1)
           {_, n} -> not (is_integer(n) and n >= 0)
         end) do
      nil -> :ok
      {key, _} -> {:error, {:invalid_limit, key}}
    end
  end

  defp supports(run, rule), do: Policy.supports(rule, run["question"], run["options"])

  defp compatible_actions(left, right, baseline, candidate) do
    same =
      left["question"] == right["question"] and
        MapSet.new(left["options"]) == MapSet.new(right["options"])

    if same or (not is_nil(baseline.routes) and not is_nil(candidate.routes)),
      do: :ok,
      else: {:error, :explicit_routes_required}
  end

  defp select_split([{first, _} | _] = pairs, nil) do
    if Enum.all?(pairs, fn {row, _} -> row["split"] == first["split"] end),
      do: {:ok, pairs},
      else: {:error, :select_a_split}
  end

  defp select_split(pairs, split) do
    name = to_string(split)

    case Enum.filter(pairs, fn {row, _} -> row["split"] == name end) do
      [] -> {:error, {:no_cases, split}}
      selected -> {:ok, selected}
    end
  end

  defp compare_pair({left, right}, baseline, candidate) do
    with {:ok, a} <- Policy.replay(baseline, left), {:ok, b} <- Policy.replay(candidate, right) do
      {:ok,
       %{
         id: left["id"],
         split: left["split"],
         group: left["group"],
         expected: left["expected"],
         baseline: measured(a, left),
         candidate: measured(b, right)
       }}
    end
  end

  defp measured(outcome, row) do
    expected = row["expected"]
    correct = if expected && outcome.action, do: outcome.action in expected

    Map.merge(outcome, %{
      labelled: not is_nil(expected),
      correct: correct,
      coverage: row["coverage"],
      duration_us: row["duration_us"],
      attempts: row["attempts"]
    })
  end

  defp calibration_row(%{"failure" => reason, "id" => id}, _) when not is_nil(reason),
    do: {:error, {:failed_observation, id}}

  defp calibration_row(row, rule) do
    with {:ok, outcome} <- Policy.replay(rule, row) do
      {:ok,
       %{id: row["id"], expected: row["expected"], score: outcome.score, action: outcome.action}}
    end
  end

  defp map_rows(rows, fun) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      case fun.(row) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      error -> error
    end
  end
end
