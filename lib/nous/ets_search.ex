defmodule Nous.ETSSearch do
  @moduledoc false

  # Project {id, downcased_title_or_nil, downcased_content}. A single select
  # preserves the table's tie order; hash table continuations reorder chunks.
  # Only the winning ids need to pull full structs out of the table.
  def search(table, spec, query, opts, fetch) do
    limit = Keyword.get(opts, :limit, 10)
    min_score = Keyword.get(opts, :min_score, 0.0)

    if limit == 0 or min_score >= 1.0 do
      {:ok, []}
    else
      query = String.downcase(query)
      pattern = if query != "", do: :binary.compile_pattern(String.codepoints(query))

      {best, _} =
        table
        |> :ets.select(spec)
        |> Enum.reduce_while({:gb_sets.empty(), 0}, fn {id, title, content}, {best, index} ->
          score = score(query, pattern, title, content)

          best =
            if score > min_score do
              keep(best, {score, -index, id}, limit)
            else
              best
            end

          if :gb_sets.size(best) == limit and elem(:gb_sets.smallest(best), 0) == 1.0 do
            {:halt, {best, index}}
          else
            {:cont, {best, index + 1}}
          end
        end)

      results =
        for {score, _, id} <- Enum.reverse(:gb_sets.to_list(best)),
            {:ok, entry} <- [fetch.(id)],
            do: {entry, score}

      {:ok, results}
    end
  end

  defp keep(best, item, limit) do
    cond do
      :gb_sets.size(best) < abs(limit) ->
        :gb_sets.add(item, best)

      limit > 0 and item > :gb_sets.smallest(best) ->
        {_, rest} = :gb_sets.take_smallest(best)
        :gb_sets.add(item, rest)

      # Enum.take/2 with a negative limit keeps the tail of the ranked list.
      limit < 0 and item < :gb_sets.largest(best) ->
        {_, rest} = :gb_sets.take_largest(best)
        :gb_sets.add(item, rest)

      true ->
        best
    end
  end

  defp score(query, pattern, nil, content), do: distance(query, pattern, content)

  defp score(query, pattern, :uncached, {title, content}) do
    score(query, pattern, String.downcase(title), String.downcase(content))
  end

  defp score(query, pattern, title, content) do
    title_score = distance(query, pattern, title) * 1.2
    if title_score >= 1.0, do: 1.0, else: max(title_score, distance(query, pattern, content))
  end

  # A Jaro match needs at least one shared character, not a shared word.
  defp distance(query, pattern, text) do
    if query != "" and :binary.match(text, pattern) == :nomatch do
      0.0
    else
      String.jaro_distance(query, text)
    end
  end
end
