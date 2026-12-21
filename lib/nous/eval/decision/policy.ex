defmodule Nous.Eval.Decision.Policy do
  @moduledoc """
  A choice-to-action rule used both on a live `Nous.decide/4` response and
  by `Nous.Eval.Decision`. Returns data, never executes an action.

      policy = Nous.Eval.Decision.Policy.new(:issue,
        signal: :probability, operator: :gt, threshold: 0.8,
        routes: %{duplicate: :support, invoice: :billing, other: :review})
      {:ok, decision} = Nous.Eval.Decision.Policy.decide(policy, response)

  Identifiers become strings. The special route `:review` and a score that
  misses the cutoff both yield `action: nil`, with different reasons. Without
  a route map the chosen label is the action. A supplied map must cover every
  option. Missing facts are not inferred: a policy on `:issue` cannot run on
  a result containing only `:team`.
  """

  alias Nous.DecisionModel.{Answer, Question, Result, SystemOneWire}
  alias Nous.Errors.DecisionModelError

  @enforce_keys [:question, :threshold, :signal, :operator, :routes, :version]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          question: String.t(),
          threshold: number(),
          signal: :probability | :confidence | :margin,
          operator: :gt | :gte,
          routes: map() | nil,
          version: String.t()
        }

  @doc """
  Create a rule. `:threshold` is required. `:operator` defaults to `:gte`.
  The signal defaults to `:probability` (winning choice probability).
  `:confidence` means the provider's own value, and `:margin` the difference
  between the two highest probabilities. Neither falls back to another signal.
  """
  @spec new(Question.id(), keyword()) :: t()
  def new(question, opts) do
    opts =
      Keyword.validate!(opts, [
        :threshold,
        :routes,
        :version,
        signal: :probability,
        operator: :gte
      ])

    threshold = Keyword.fetch!(opts, :threshold)

    unless is_number(threshold) and threshold >= 0 and threshold <= 1,
      do: raise(ArgumentError, "threshold must be a number in [0, 1]")

    unless opts[:signal] in [:probability, :confidence, :margin],
      do: raise(ArgumentError, "signal must be :probability, :confidence or :margin")

    unless opts[:operator] in [:gt, :gte],
      do: raise(ArgumentError, "operator must be :gt or :gte")

    %__MODULE__{
      question: name!(question),
      threshold: threshold,
      signal: opts[:signal],
      operator: opts[:operator],
      routes: routes!(opts[:routes]),
      version: name!(Keyword.get(opts, :version, "1"))
    }
  end

  defp routes!(nil), do: nil

  defp routes!(routes) when is_map(routes) do
    normalized =
      Map.new(routes, fn
        {key, :review} -> {name!(key), nil}
        {key, value} -> {name!(key), name!(value)}
      end)

    if map_size(normalized) != map_size(routes), do: raise(ArgumentError, "duplicate route label")
    normalized
  end

  defp name!(value) when is_atom(value) and not is_nil(value), do: Atom.to_string(value)
  defp name!(value) when is_binary(value) and value != "", do: value
  defp name!(_), do: raise(ArgumentError, "expected a nonempty name")

  @doc "Apply the rule to a live response. A technical failure is a review, never a negative answer."
  @spec decide(t(), {:ok, Result.t()} | {:error, DecisionModelError.t()}) ::
          {:ok, map()} | {:error, term()}
  def decide(policy, {:ok, %Result{answers: answers}}) do
    case Enum.find(answers, fn {id, _} -> Question.key_string(id) == policy.question end) do
      {_, %Answer{type: :choice} = answer} ->
        decide_choice(policy, answer)

      _ ->
        {:error, {:not_replayable, policy.question}}
    end
  end

  def decide(_, {:error, %DecisionModelError{reason: reason}}), do: failure(to_string(reason))

  defp decide_choice(policy, %{choice: choice, probabilities: pairs, confidence: confidence}) do
    with true <- SystemOneWire.valid_choice?(pairs, choice, confidence),
         {keys, probabilities} = Enum.unzip(pairs),
         options = Enum.map(keys, &Question.key_string/1),
         true <- options == Enum.uniq(options),
         :ok <- supports(policy, policy.question, options) do
      evaluate(policy, Question.key_string(choice), probabilities, confidence)
    else
      false -> failure("invalid_response")
      {:error, _} = error -> error
    end
  end

  @doc false
  def supports(policy, question, options) do
    cond do
      policy.question != question ->
        {:error, {:not_replayable, policy.question}}

      policy.routes && not Enum.all?(options, &Map.has_key?(policy.routes, &1)) ->
        {:error, {:not_replayable, :missing_route}}

      true ->
        :ok
    end
  end

  @doc false
  def replay(_, %{"failure" => reason}) when is_binary(reason), do: failure(reason)

  def replay(policy, row),
    do: evaluate(policy, row["choice"], row["probabilities"], row["confidence"])

  defp failure(reason) do
    {:ok, %{choice: nil, score: nil, action: nil, reason: :failure, failure: reason}}
  end

  defp evaluate(policy, choice, probabilities, confidence) do
    score = signal(policy.signal, probabilities, confidence)
    route = if policy.routes, do: Map.fetch!(policy.routes, choice), else: choice

    cond do
      is_nil(score) ->
        {:error, {:not_replayable, policy.signal}}

      is_nil(route) ->
        outcome(choice, score, nil, :policy_review)

      score > policy.threshold or (policy.operator == :gte and score == policy.threshold) ->
        outcome(choice, score, route, :automatic)

      true ->
        outcome(choice, score, nil, :below_threshold)
    end
  end

  defp outcome(choice, score, action, reason) do
    {:ok, %{choice: choice, score: score, action: action, reason: reason, failure: nil}}
  end

  defp signal(:confidence, _, confidence), do: confidence
  defp signal(:probability, probabilities, _), do: Enum.max(probabilities)
  defp signal(:margin, [_], _), do: nil

  defp signal(:margin, probabilities, _) do
    {first, second} =
      Enum.reduce(probabilities, {0.0, 0.0}, fn
        p, {first, _} when p >= first -> {p, first}
        p, {first, second} -> {first, max(second, p)}
      end)

    first - second
  end
end
