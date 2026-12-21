defmodule Nous.Eval.Decision.Recording do
  @moduledoc false

  alias Nous.{CanonicalJSON, DecisionModel}
  alias Nous.DecisionModel.{Answer, Defang, Question, Result, SystemOneWire}
  alias Nous.Errors.DecisionModelError

  @schema "nous.decision/1"
  @header ~w(schema question options rubric model backend deployment cases)
  @identity ~w(id revision group split expected)
  @fields @identity ++
            ~w(rendered choice probabilities confidence failure coverage duration_us attempts)
  @counts ~w(input_tokens output_tokens cached_tokens cost_nusd)
  @attempt @counts ++ ~w(served_model price_source failure)
  @failures ~w(timeout oversize http backend_dead unavailable invalid_response unknown_label)
  @file_limit 64 * 1024 * 1024

  @type t :: %{required(String.t()) => term()}

  def record(cases, %DecisionModel{} = model, questions, opts) do
    opts = Keyword.validate!(opts, [:render, :deployment, :meter, :timeout])

    with [%Question{type: :choice} = question] <- Question.normalize!(questions),
         {:ok, rows} <- prepare(cases),
         :ok <- unique(rows),
         :ok <- groups(rows) do
      recording = %{
        "schema" => @schema,
        "backend" => inspect(model.backend),
        "model" => model.model,
        "deployment" => opts[:deployment],
        "question" => Question.key_string(question.id),
        "options" => Enum.map(question.criteria, fn {key, _} -> Question.key_string(key) end),
        "rubric" => CanonicalJSON.hash(CanonicalJSON.plain(question)),
        "cases" => rows
      }

      with :ok <- header(recording) do
        observations =
          Enum.zip_with(cases, rows, fn input, row ->
            observe(input, row, model, question, opts)
          end)

        recording = %{recording | "cases" => observations}
        with :ok <- validate_rows(recording), do: {:ok, recording}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :expected_one_choice_question}
    end
  end

  # Check all case identities before making even the first paid request.
  defp prepare([_ | _] = cases) do
    Enum.reduce_while(cases, {:ok, []}, fn input, {:ok, acc} ->
      case prepare_case(input) do
        {:ok, row} -> {:cont, {:ok, [row | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp prepare(_), do: {:error, :empty_cases}

  defp prepare_case(%{id: id, state: state} = input) do
    row = %{
      "id" => id,
      "revision" => CanonicalJSON.hash(state),
      "group" => Map.get(input, :group, id),
      "split" => text(Map.get(input, :split, :preview)),
      "expected" => expected(input[:expected]),
      "coverage" => text(Map.get(input, :coverage, :unknown))
    }

    if valid_identity?(row) and
         Enum.all?(Map.keys(input), &(&1 in [:id, :state, :expected, :group, :split, :coverage])),
       do: {:ok, row},
       else: {:error, :invalid_case}
  end

  defp prepare_case(_), do: {:error, :invalid_case}

  defp text(value) when is_atom(value) and not is_nil(value), do: Atom.to_string(value)
  defp text(value), do: value
  defp expected(nil), do: nil

  defp expected(value),
    do: value |> List.wrap() |> Enum.map(&text/1) |> Enum.uniq() |> Enum.sort()

  defp observe(input, row, model, question, opts) do
    state = if opts[:render], do: opts[:render].(input.state), else: input.state
    rendered = CanonicalJSON.hash(Defang.defang_term(state))

    {duration, reply} =
      :timer.tc(fn ->
        DecisionModel.decide(model, state, [question], Keyword.take(opts, [:timeout]))
      end)

    result = answer(reply, question)

    row
    |> Map.merge(result)
    |> Map.merge(%{
      "rendered" => rendered,
      "duration_us" => duration,
      "attempts" => attempts(input.id, reply, opts[:meter], result["failure"])
    })
  end

  defp answer(
         {:ok, %Result{answers: [{id, %Answer{type: :choice} = answer}]}},
         %{id: id} = question
       ) do
    with true <-
           SystemOneWire.valid_choice?(answer.probabilities, answer.choice, answer.confidence),
         {keys, probabilities} = Enum.unzip(answer.probabilities),
         true <- keys == Enum.map(question.criteria, &elem(&1, 0)) do
      %{
        "choice" => Question.key_string(answer.choice),
        "probabilities" => probabilities,
        "confidence" => answer.confidence,
        "failure" => nil
      }
    else
      false -> failed(:invalid_response)
    end
  end

  defp answer({:ok, %Result{}}, _), do: failed(:invalid_response)
  defp answer({:error, %DecisionModelError{reason: reason}}, _), do: failed(reason)

  defp failed(reason),
    do: %{"choice" => nil, "probabilities" => nil, "confidence" => nil, "failure" => text(reason)}

  defp attempts(id, reply, meter, failure) do
    usage =
      case reply do
        {:ok, result} -> Map.put(result.usage, :served_model, result.served_model)
        {:error, _} -> %{}
      end

    if meter do
      entries = meter.(id, reply)

      unless match?([_ | _], entries) and Enum.all?(entries, &is_map/1),
        do: raise(ArgumentError, "meter must return a nonempty list of attempt maps")

      entries
      |> List.update_at(-1, fn final ->
        usage |> Map.merge(final) |> Map.put(:failure, failure)
      end)
      |> Enum.map(&attempt/1)
    else
      [attempt(Map.put(usage, :failure, failure))]
    end
  end

  defp attempt(entry) do
    entry
    |> Map.take([
      :input_tokens,
      :output_tokens,
      :cached_tokens,
      :cost_nusd,
      :price_source,
      :served_model,
      :failure
    ])
    |> CanonicalJSON.plain()
  end

  def save(recording, path) do
    with :ok <- validate(recording) do
      bytes = JSON.encode_to_iodata!(recording)

      if IO.iodata_length(bytes) <= @file_limit,
        do: File.write(path, bytes),
        else: {:error, :file_too_large}
    end
  end

  def load(path) do
    with {:ok, recording} <- load_for_comparison(path),
         :ok <- unique(recording["cases"]) do
      {:ok, recording}
    end
  end

  # Pairing checks uniqueness across both files so it can report missing IDs too.
  def load_for_comparison(path) do
    with {:ok, data} <- Nous.YAML.read_regular_file(path, @file_limit),
         {recording, nil, ""} <- JSON.decode(data, nil, object_finish: &unique_object/2),
         :ok <- validate_content(recording) do
      {:ok, recording}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_recording}
    end
  end

  defp unique_object(fields, acc) do
    map = Map.new(fields)
    if map_size(map) == length(fields), do: {map, acc}, else: {:duplicate_fields, acc}
  end

  def validate(recording) do
    with :ok <- validate_content(recording), do: unique(recording["cases"])
  end

  defp validate_content(recording) do
    with :ok <- header(recording), :ok <- validate_rows(recording), do: groups(recording["cases"])
  end

  defp header(%{"schema" => @schema, "cases" => [_ | _], "options" => options} = rec) do
    if exact_keys?(rec, @header) and name?(rec["question"]) and names?(options) and
         fingerprint?(rec["rubric"]) and name?(rec["backend"]) and optional_name?(rec["model"]) and
         optional_name?(rec["deployment"]),
       do: :ok,
       else: {:error, :invalid_header}
  end

  defp header(_), do: {:error, :invalid_recording}

  defp validate_rows(rec) do
    options = rec["options"]

    case Enum.find_index(rec["cases"], &(not valid_row?(&1, options))) do
      nil -> :ok
      index -> {:error, {:invalid_observation, index + 1}}
    end
  end

  defp valid_row?(row, options) do
    is_map(row) and exact_keys?(row, @fields) and valid_identity?(row) and
      fingerprint?(row["rendered"]) and
      count?(row["duration_us"]) and valid_attempts?(row["attempts"], row["failure"]) and
      valid_answer?(row, options)
  end

  defp valid_identity?(row) do
    name?(row["id"]) and fingerprint?(row["revision"]) and name?(row["group"]) and
      row["split"] in ~w(preview tune holdout) and row["coverage"] in ~w(unknown full truncated) and
      (is_nil(row["expected"]) or names?(row["expected"]))
  end

  defp valid_answer?(
         %{
           "failure" => nil,
           "probabilities" => ps,
           "choice" => winner,
           "confidence" => confidence
         },
         options
       ) do
    is_list(ps) and length(ps) == length(options) and
      SystemOneWire.valid_choice?(Enum.zip(options, ps), winner, confidence)
  end

  defp valid_answer?(
         %{"choice" => nil, "probabilities" => nil, "confidence" => nil, "failure" => reason},
         _
       ),
       do: reason in @failures

  defp valid_answer?(_, _), do: false

  defp valid_attempts?([_ | _] = entries, failure) do
    Enum.all?(entries, &valid_attempt?/1) and List.last(entries)["failure"] == failure
  end

  defp valid_attempts?(_, _), do: false

  defp valid_attempt?(entry) do
    is_map(entry) and Enum.all?(Map.keys(entry), &(&1 in @attempt)) and
      Enum.all?(@counts, &(is_nil(entry[&1]) or count?(entry[&1]))) and
      (is_nil(entry["failure"]) or entry["failure"] in @failures) and
      optional_name?(entry["served_model"]) and
      (is_nil(entry["cost_nusd"]) or name?(entry["price_source"])) and
      optional_name?(entry["price_source"])
  end

  defp fingerprint?(value),
    do: is_binary(value) and Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, value)

  defp count?(n), do: is_integer(n) and n >= 0
  defp name?(s), do: is_binary(s) and s != ""
  defp names?([_ | _] = names), do: Enum.all?(names, &name?/1) and names == Enum.uniq(names)
  defp names?(_), do: false
  defp optional_name?(s), do: is_nil(s) or name?(s)

  defp exact_keys?(map, keys),
    do: map_size(map) == length(keys) and Enum.all?(keys, &Map.has_key?(map, &1))

  defp unique(rows) do
    case duplicates(ids(rows)) do
      [] -> :ok
      ids -> {:error, {:duplicate_ids, ids}}
    end
  end

  defp ids(rows), do: Enum.frequencies_by(rows, & &1["id"])
  defp duplicates(ids), do: for({id, count} <- ids, count > 1, do: id) |> Enum.sort()

  defp groups(rows) do
    Enum.reduce_while(rows, %{}, fn row, groups ->
      group = row["group"]
      split = row["split"]

      case Map.get(groups, group) do
        nil -> {:cont, Map.put(groups, group, split)}
        ^split -> {:cont, groups}
        _ -> {:halt, {:error, {:group_crosses_splits, group}}}
      end
    end)
    |> case do
      %{} -> :ok
      error -> error
    end
  end

  def pair(a, b) do
    with :ok <- validate_content(a),
         :ok <- validate_content(b),
         :ok <- same_ids(a["cases"], b["cases"]) do
      right = Map.new(b["cases"], &{&1["id"], &1})
      pairs = Enum.map(a["cases"], &{&1, Map.fetch!(right, &1["id"])})

      case Enum.find(pairs, fn {x, y} -> Enum.any?(@identity, &(x[&1] != y[&1])) end) do
        nil -> {:ok, pairs}
        {x, _} -> {:error, {:case_changed, x["id"]}}
      end
    end
  end

  defp same_ids(left, right) do
    a = ids(left)
    b = ids(right)
    missing = for id <- Map.keys(a), not Map.has_key?(b, id), do: id
    extra = for id <- Map.keys(b), not Map.has_key?(a, id), do: id
    duplicate = duplicates(a) ++ duplicates(b)

    if missing == [] and extra == [] and duplicate == [],
      do: :ok,
      else:
        {:error,
         {:unpaired,
          %{missing: Enum.sort(missing), extra: Enum.sort(extra), duplicate: duplicate}}}
  end
end
