defmodule Nous.Eval.Scorer.Registry do
  @moduledoc false

  alias Nous.Eval.Scorer.Spec
  alias Nous.Util

  @builtin %{
    "equals" => Nous.Eval.Scorers.Equals,
    "similarity" => Nous.Eval.Scorers.Similarity,
    "contains" => Nous.Eval.Scorers.Contains,
    "not_contains" => Nous.Eval.Scorers.NotContains,
    "regex" => Nous.Eval.Scorers.Regex,
    "output_schema" => Nous.Eval.Scorers.OutputSchema,
    "trajectory" => Nous.Eval.Scorers.Trajectory,
    "tool_args" => Nous.Eval.Scorers.ToolArgs,
    "tool_count" => Nous.Eval.Scorers.ToolCount,
    "no_tool_errors" => Nous.Eval.Scorers.NoToolErrors,
    "guard_verdict" => Nous.Eval.Scorers.GuardVerdict,
    "max_cost" => Nous.Eval.Scorers.MaxCost,
    "max_latency" => Nous.Eval.Scorers.MaxLatency,
    "max_tokens" => Nous.Eval.Scorers.MaxTokens,
    "output_retries" => Nous.Eval.Scorers.OutputRetries,
    "judge" => Nous.Eval.Scorers.Judge
  }

  # Composition keys every declaration may carry, next to the scorer's own
  # options.
  @spec_keys %{"required" => :required, "weight" => :weight, "skippable" => :skippable}

  @spec resolve(String.t(), map()) :: {:ok, Spec.t()} | {:error, String.t()}
  def resolve(name, opts \\ %{}) when is_binary(name) and is_map(opts) do
    with {:ok, module} <- lookup(name),
         {:ok, allowed} <- allowed_keys(name, module),
         {:ok, composition, scorer_opts} <- split_opts(name, opts, allowed),
         :ok <- validate_composition(name, composition) do
      {:ok, struct!(Spec, [module: module, opts: scorer_opts] ++ composition)}
    end
  end

  defp lookup(name) do
    table = Map.merge(@builtin, Application.get_env(:nous, :eval_scorers, %{}))

    case Map.fetch(table, name) do
      {:ok, module} when is_atom(module) -> {:ok, module}
      _ -> {:error, "unknown scorer #{inspect(name)}"}
    end
  end

  defp allowed_keys(name, module) do
    if Util.exports?(module, :option_keys, 0) do
      {:ok, Map.new(module.option_keys(), &{Atom.to_string(&1), &1})}
    else
      {:error, "scorer #{inspect(name)} cannot be configured from a dataset file"}
    end
  end

  defp split_opts(name, opts, allowed) do
    opts
    |> Enum.reduce_while({:ok, [], []}, fn {key, value}, {:ok, composition, scorer_opts} ->
      cond do
        not is_binary(key) ->
          {:halt, {:error, "scorer #{inspect(name)}: option keys must be strings"}}

        Map.has_key?(@spec_keys, key) ->
          {:cont, {:ok, [{@spec_keys[key], value} | composition], scorer_opts}}

        Map.has_key?(allowed, key) ->
          {:cont, {:ok, composition, [{allowed[key], value} | scorer_opts]}}

        true ->
          {:halt, {:error, "scorer #{inspect(name)}: unknown option #{inspect(key)}"}}
      end
    end)
    |> case do
      {:ok, composition, scorer_opts} -> {:ok, Enum.reverse(composition), Enum.sort(scorer_opts)}
      error -> error
    end
  end

  defp validate_composition(name, composition) do
    Enum.reduce_while(composition, :ok, fn
      {key, value}, :ok when key in [:required, :skippable] and is_boolean(value) ->
        {:cont, :ok}

      {:weight, value}, :ok when is_number(value) and value >= 0 ->
        {:cont, :ok}

      {key, value}, :ok ->
        {:halt, {:error, "scorer #{inspect(name)}: invalid #{key} #{inspect(value)}"}}
    end)
  end
end
