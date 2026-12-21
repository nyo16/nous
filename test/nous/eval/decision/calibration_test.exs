defmodule Nous.Eval.Decision.CalibrationTest do
  use ExUnit.Case, async: true

  alias Nous.Eval.Decision.Calibration

  test "mixed numeric ties move together, including scores at both endpoints" do
    rows = [
      row("a", 0, "support"),
      row("b", 1.0, "sales", ["support", "sales"]),
      row("c", 1, "sales"),
      row("d", -0.0, "sales")
    ]

    none = %{operator: :gt, threshold: 1.0, automatic: 0, wrong: 0, reviews: 4}
    high = %{operator: :gte, threshold: 1.0, automatic: 2, wrong: 1, reviews: 2}
    all = %{operator: :gte, threshold: 0.0, automatic: 4, wrong: 2, reviews: 0}

    assert {:ok, result} = Calibration.sweep(rows, 2, 1)
    assert result.frontier == [none, high, all]
    assert result.feasible
    assert result.best == high

    assert {:ok, result} = Calibration.sweep(rows, 1, 1)
    refute result.feasible
    assert result.best == nil
    assert result.min_wrong_at_capacity == 2
    assert result.min_reviews_at_error_limit == 2
  end

  test "reviewing everything can satisfy both counts but never qualifies as best" do
    rows = [row("a", 1.0, "sales"), row("b", 0.8, "support")]

    assert {:ok, result} = Calibration.sweep(rows, 2, 0)
    refute result.feasible
    assert result.best == nil
    assert result.min_wrong_at_capacity == 0
    assert result.min_reviews_at_error_limit == 2
  end

  test "structural reviews cannot be cleared by any cutoff" do
    rows = [row("a", nil, "support"), row("b", 0.9, nil)]
    assert {:ok, result} = Calibration.sweep(rows, 1, 2)
    refute result.feasible
    assert result.min_wrong_at_capacity == nil
    assert result.min_reviews_at_error_limit == 2

    assert result.frontier == [
             %{operator: :gt, threshold: 1.0, automatic: 0, wrong: 0, reviews: 2}
           ]
  end

  test "labels are required even for forced reviews" do
    for missing <- [nil, []], action <- [nil, "support"] do
      rows = [row("a", 1.0, "support"), row("b", 0.5, action, missing)]
      assert {:error, :missing_labels} = Calibration.sweep(rows, 2, 0)
    end
  end

  test "agrees with independent replay at every cutoff across review and error limits" do
    rows = [
      row("a", 0.4, "sales"),
      row("b", nil, "sales"),
      row("c", 0.9, "support"),
      row("d", 1.0, nil),
      row("e", 0.4, "sales", ["finance", "sales"]),
      row("f", 0.7, "sales"),
      row("g", 0, "support"),
      row("h", 0.8, "support")
    ]

    frontier = [
      replay(rows, :gt, 1.0) | Enum.map([0.9, 0.8, 0.7, 0.4, 0.0], &replay(rows, :gte, &1))
    ]

    for reviews <- 0..length(rows), wrong <- 0..3 do
      capacity = Enum.filter(frontier, &(&1.reviews <= reviews))
      within_limit = Enum.filter(frontier, &(&1.wrong <= wrong))
      feasible = Enum.filter(capacity, &(&1.automatic > 0 and &1.wrong <= wrong))
      best = Enum.max_by(feasible, & &1.automatic, fn -> nil end)

      assert {:ok, result} = Calibration.sweep(rows, reviews, wrong)
      assert result.frontier == frontier
      assert result.best == best
      assert result.feasible == (best != nil)

      assert result.min_wrong_at_capacity ==
               Enum.min(Enum.map(capacity, & &1.wrong), fn -> nil end)

      assert result.min_reviews_at_error_limit == Enum.min(Enum.map(within_limit, & &1.reviews))
    end
  end

  defp row(id, score, action, expected \\ ["support"]) do
    %{id: id, score: score, action: action, expected: expected}
  end

  defp replay(rows, operator, threshold) do
    automatic =
      Enum.filter(rows, fn row ->
        row.score != nil and row.action != nil and
          (row.score > threshold or (operator == :gte and row.score == threshold))
      end)

    %{
      operator: operator,
      threshold: threshold,
      automatic: length(automatic),
      reviews: length(rows) - length(automatic),
      wrong: Enum.count(automatic, &(&1.action not in &1.expected))
    }
  end
end
