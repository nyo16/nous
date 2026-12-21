defmodule Nous.Eval.Decision.Report do
  @moduledoc false

  alias Nous.Eval.Stats

  def build(left, right, baseline, candidate, rows, limits) do
    before = summary(left, baseline, rows, :baseline)
    after_ = summary(right, candidate, rows, :candidate)
    changed = Enum.filter(rows, &(&1.baseline.action != &1.candidate.action))

    %{
      baseline: before,
      candidate: after_,
      cases: rows,
      changed_actions: length(changed),
      changed_labels: Enum.count(rows, &(&1.baseline.choice != &1.candidate.choice)),
      same_label_changes: Enum.count(changed, &(&1.baseline.choice == &1.candidate.choice)),
      entered_review: Enum.count(changed, &is_nil(&1.candidate.action)),
      left_review: Enum.count(changed, &is_nil(&1.baseline.action)),
      gate: gate(after_, rows, limits)
    }
  end

  defp summary(recording, policy, rows, side) do
    outcomes = Enum.map(rows, &Map.fetch!(&1, side))
    times = Enum.sort(Enum.map(outcomes, & &1.duration_us))
    attempts = Enum.flat_map(outcomes, & &1.attempts)
    unknown = Enum.count(attempts, &is_nil(&1["cost_nusd"]))
    known = Enum.reduce(attempts, 0, &((&1["cost_nusd"] || 0) + &2))
    metrics = counts(outcomes)
    groups = MapSet.new(rows, & &1.group)
    independent = MapSet.size(groups) == length(rows)

    Map.merge(metrics, %{
      inference: Map.drop(recording, ["cases"]),
      policy: Map.from_struct(policy),
      attempts: length(attempts),
      unpriced_attempts: unknown,
      known_cost_nusd: known,
      cost_nusd: if(unknown == 0, do: known),
      p95_us: Enum.at(times, div(95 * length(times) - 1, 100)),
      failures: Enum.count(outcomes, &(&1.reason == :failure)),
      unverified_inputs: Enum.count(outcomes, &(&1.coverage != "full")),
      by_expected: breakdown(rows, side),
      independent_groups: independent,
      upper_error_95: if(independent, do: upper_bound(metrics))
    })
  end

  defp counts(outcomes) do
    n = length(outcomes)
    automatic = Enum.count(outcomes, &(not is_nil(&1.action)))
    labelled = Enum.count(outcomes, & &1.labelled)
    measured = Enum.count(outcomes, &is_boolean(&1.correct))
    wrong = Enum.count(outcomes, &(&1.correct == false))

    %{
      cases: n,
      labelled: labelled,
      labelled_automatic: measured,
      automatic: automatic,
      reviews: n - automatic,
      wrong: if(measured > 0, do: wrong),
      automatic_error_rate: if(measured > 0, do: wrong / measured),
      wrong_per_case: if(labelled == n, do: wrong / n)
    }
  end

  defp breakdown(rows, side) do
    rows
    |> Enum.flat_map(fn row ->
      for label <- row.expected || [], do: {label, Map.fetch!(row, side)}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {label, outcomes} -> {label, counts(outcomes)} end)
  end

  defp upper_bound(%{automatic: n, labelled_automatic: n, wrong: wrong}) when n > 0 do
    {:ok, %{ci: {_, high}}} = Stats.clopper_pearson(wrong, n, confidence: 0.90)
    high
  end

  defp upper_bound(_), do: nil

  defp gate(_, _, []), do: %{status: :preview, breaches: [], insufficient: [], limits: %{}}

  defp gate(m, rows, limits) do
    rate = limits[:max_error_rate]
    minimum_error = if m.automatic > 0 and m.wrong != nil, do: m.wrong / m.automatic

    breaches = [
      reviews: exceeds?(m.reviews, limits[:max_reviews]),
      wrong: exceeds?(m.wrong, limits[:max_wrong]),
      error_rate: exceeds?(minimum_error, rate),
      cost: exceeds?(m.known_cost_nusd, limits[:max_cost_nusd]),
      latency: exceeds?(m.p95_us, limits[:max_p95_us])
    ]

    insufficient = [
      not_holdout: Enum.any?(rows, &(&1.split != "holdout")),
      missing_labels: m.labelled < m.cases,
      no_automatic_cases: m.automatic == 0,
      repeated_group: not m.independent_groups,
      failures: m.failures > 0,
      input_coverage: m.unverified_inputs > 0,
      unknown_cost: not is_nil(limits[:max_cost_nusd]) and m.unpriced_attempts > 0,
      missing_risk_target: is_nil(rate),
      sample_size: exceeds?(m.upper_error_95, rate) and not exceeds?(m.automatic_error_rate, rate)
    ]

    breaches = for {name, true} <- breaches, do: name
    insufficient = for {name, true} <- insufficient, do: name

    status =
      cond do
        breaches != [] -> :reject
        insufficient != [] -> :insufficient_evidence
        true -> :pass
      end

    %{status: status, breaches: breaches, insufficient: insufficient, limits: Map.new(limits)}
  end

  defp exceeds?(value, limit), do: is_number(value) and is_number(limit) and value > limit

  def render(%{frontier: _, best: best} = report) do
    outcome =
      if best do
        "Feasible cutoff: #{operator(best.operator)} #{best.threshold} (#{best.automatic} automatic, #{best.reviews} reviews, #{best.wrong} wrong)"
      else
        "No feasible cutoff with any automatic decisions."
      end

    Enum.join(
      [
        "Decision Check · tune only · #{report.signal}",
        outcome,
        "Fewest wrong at capacity: #{value(report.min_wrong_at_capacity)}; fewest reviews at error limit: #{report.min_reviews_at_error_limit}",
        "Check the selected rule on a separate holdout before release."
      ],
      "\n"
    )
  end

  def render(%{gate: gate} = report) do
    changes =
      for row <- report.cases,
          row.baseline.action != row.candidate.action or row.baseline.failure != nil or
            row.candidate.failure != nil do
        "  #{inspect(row.id)}: #{describe(row.baseline)} -> #{describe(row.candidate)}"
      end

    source =
      if report.candidate.inference["backend"] == "illustration",
        do: "synthetic demo",
        else: "offline"

    [
      "Decision Check · #{count(report.candidate.cases, "paired case")} · #{source}",
      summary_line("Baseline", report.baseline),
      summary_line("Candidate", report.candidate),
      "#{count(report.changed_actions, "action")} changed (#{report.same_label_changes} with the same label); #{report.entered_review} entered review, #{report.left_review} left review.",
      changes,
      "Gate: #{gate.status}",
      reasons("Breaches", gate.breaches),
      reasons("Insufficient evidence", gate.insufficient)
    ]
    |> List.flatten()
    |> Enum.join("\n")
  end

  defp summary_line(label, m) do
    rule = m.policy

    quality =
      case m.labelled_automatic do
        0 -> "no labelled automatic decisions"
        n -> "#{m.wrong}/#{n} labelled automatic decisions wrong"
      end

    "#{label} (#{rule.signal} #{operator(rule.operator)} #{rule.threshold}): " <>
      "#{m.automatic} automatic, #{count(m.reviews, "review")}, #{count(m.failures, "failure")}; " <>
      quality <> historical(m)
  end

  defp historical(%{inference: %{"backend" => "illustration"}}), do: ""

  defp historical(m) do
    cost =
      case m.cost_nusd do
        nil when m.known_cost_nusd > 0 -> "at least #{m.known_cost_nusd} nano-USD (partial)"
        nil -> "unknown"
        n -> "#{n} nano-USD"
      end

    "; historical p95: #{Float.round(m.p95_us / 1000, 2)} ms, cost: #{cost}"
  end

  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  defp operator(:gt), do: ">"
  defp operator(:gte), do: ">="
  defp value(nil), do: "unknown"
  defp value(n), do: to_string(n)
  defp reasons(_, []), do: []
  defp reasons(label, reasons), do: "#{label}: #{Enum.join(reasons, ", ")}"
  defp describe(%{reason: :failure} = d), do: "review (#{inspect(d.failure)})"

  defp describe(d) do
    action = if d.action, do: inspect(d.action), else: "review"
    "#{action} (#{inspect(d.choice)}, #{d.score}, #{d.reason})"
  end
end
