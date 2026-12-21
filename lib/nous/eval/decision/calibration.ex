defmodule Nous.Eval.Decision.Calibration do
  @moduledoc false

  @type point :: %{
          operator: :gt | :gte,
          threshold: number(),
          reviews: non_neg_integer(),
          wrong: non_neg_integer(),
          automatic: non_neg_integer()
        }

  @type result :: %{
          feasible: boolean(),
          best: point() | nil,
          min_wrong_at_capacity: non_neg_integer() | nil,
          min_reviews_at_error_limit: non_neg_integer(),
          frontier: [point()]
        }

  @spec sweep([map()], non_neg_integer(), non_neg_integer()) ::
          {:ok, result()} | {:error, :missing_labels}
  def sweep(rows, max_reviews, max_wrong) do
    if Enum.any?(rows, &(&1.expected in [nil, []])) do
      {:error, :missing_labels}
    else
      none = %{operator: :gt, threshold: 1.0, reviews: length(rows), wrong: 0, automatic: 0}

      points =
        rows
        |> Enum.reduce(%{}, &count/2)
        |> Enum.sort(:desc)
        |> Enum.scan(none, &include_group/2)

      frontier = [none | points]
      # Each lower cutoff decreases reviews and never decreases wrong assignments.
      at_capacity = Enum.find(frontier, &(&1.reviews <= max_reviews))

      at_limit =
        Enum.reduce_while(points, none, fn point, previous ->
          if point.wrong <= max_wrong, do: {:cont, point}, else: {:halt, previous}
        end)

      feasible = at_limit.automatic > 0 and at_limit.reviews <= max_reviews

      {:ok,
       %{
         feasible: feasible,
         best: if(feasible, do: at_limit),
         min_wrong_at_capacity: at_capacity && at_capacity.wrong,
         min_reviews_at_error_limit: at_limit.reviews,
         frontier: frontier
       }}
    end
  end

  defp count(%{score: nil}, groups), do: groups
  defp count(%{action: nil}, groups), do: groups

  defp count(row, groups) do
    wrong = if row.action in row.expected, do: 0, else: 1
    # Numeric ties must share a map key even when one score is an integer.
    Map.update(groups, row.score + 0.0, {1, wrong}, fn {size, errors} ->
      {size + 1, errors + wrong}
    end)
  end

  defp include_group({score, {size, errors}}, previous) do
    %{
      operator: :gte,
      threshold: score,
      reviews: previous.reviews - size,
      wrong: previous.wrong + errors,
      automatic: previous.automatic + size
    }
  end
end
