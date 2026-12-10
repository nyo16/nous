defmodule Nous.Eval.CLI do
  @moduledoc false
  # Pure (Mix-free) helpers backing `Mix.Nous.CLI` for eval tasks: task module
  # resolution, splits, budgets, tags, gates, store run/baseline operations,
  # report rendering, exit-code evaluation and error formatting.
  #
  # Nothing here turns command-line text into a new atom. Task modules go
  # through `Module.safe_concat/1` (an atom that does not exist is an error,
  # not a new atom), and splits and gate metrics go through literal tables or
  # `Nous.Eval.Compare.Metric.parse/1`.

  alias Nous.Eval.{Case, Compare, Reporter, Run, Store}
  alias Nous.Eval.Compare.Metric

  @splits Map.new(Case.splits(), &{&1, &1})

  @doc false
  @spec task_module(String.t() | nil) :: {:ok, module()} | {:error, String.t()}
  def task_module(nil), do: {:error, "missing --task MODULE"}

  def task_module(name) when is_binary(name) do
    {:ok, Module.safe_concat([name])}
  rescue
    ArgumentError -> {:error, "unknown task module #{inspect(name)}"}
  end

  @doc false
  # `--split train,val` → `["train", "val"]`, checked against the known splits.
  @spec splits(String.t() | nil) :: {:ok, [String.t()] | nil} | {:error, String.t()}
  def splits(nil), do: {:ok, nil}

  def splits(text) do
    text
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reduce_while({:ok, []}, fn split, {:ok, acc} ->
      case lookup(@splits, split, "--split") do
        {:ok, split} -> {:cont, {:ok, [split | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, []} -> {:error, "--split needs at least one split"}
      {:ok, splits} -> {:ok, Enum.reverse(splits)}
      error -> error
    end
  end

  @doc false
  # The `budget:` option from `--budget-cost`, `--budget-tokens` and
  # `--budget-samples`; `nil` without any.
  @spec budget(keyword()) :: keyword() | nil
  def budget(opts) do
    case [
           max_cost: opts[:budget_cost],
           max_tokens: opts[:budget_tokens],
           max_samples: opts[:budget_samples]
         ]
         |> Enum.reject(fn {_key, value} -> is_nil(value) end) do
      [] -> nil
      budget -> budget
    end
  end

  @doc false
  # Every `--tag` (repeatable, each possibly comma-separated), as strings.
  @spec tags(keyword()) :: [String.t()] | nil
  def tags(opts) do
    case opts
         |> Keyword.get_values(:tag)
         |> Enum.flat_map(&String.split(&1, ",", trim: true))
         |> Enum.map(&String.trim/1)
         |> Enum.reject(&(&1 == "")) do
      [] -> nil
      tags -> tags
    end
  end

  @doc false
  # The `Nous.Eval.Compare` gate from `--gate`, `--margin`, `--max-error-rate`.
  @spec gate(keyword()) :: {:ok, map()} | {:error, String.t()}
  def gate(opts) do
    with {:ok, metrics} <- metrics(Keyword.get(opts, :gate)),
         {:ok, margin} <- unit(opts, :margin, 0.0, "--margin"),
         {:ok, max_error_rate} <- unit(opts, :max_error_rate, 0.0, "--max-error-rate") do
      {:ok, %{metrics: metrics, margin: margin, max_error_rate: max_error_rate}}
    end
  end

  defp metrics(nil), do: {:ok, [:pass_rate]}

  defp metrics(text) do
    text
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, acc} ->
      case Metric.parse(name) do
        {:ok, metric} ->
          {:cont, {:ok, [metric | acc]}}

        {:error, _} ->
          {:halt,
           {:error,
            "unknown --gate metric #{inspect(name)}; expected pass_rate, case_score or scorer:NAME"}}
      end
    end)
    |> case do
      {:ok, []} -> {:error, "--gate needs at least one metric"}
      {:ok, metrics} -> {:ok, metrics |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp unit(opts, key, default, flag) do
    case Keyword.get(opts, key, default) do
      value when value >= 0 and value < 1 -> {:ok, value / 1}
      value -> {:error, "#{flag} must be in [0, 1), got #{value}"}
    end
  end

  @doc false
  @spec label(String.t() | nil, String.t()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def label(nil, _flag), do: {:ok, nil}

  def label(label, flag) do
    case Store.validate_label(label) do
      :ok -> {:ok, label}
      {:error, _} -> {:error, "invalid #{flag} #{inspect(label)}: use a-z, 0-9, '.', '_', '-'"}
    end
  end

  # ── stores ─────────────────────────────────────────────────────────────────

  @doc false
  # A run by id, or the run a label points at (`baseline:LABEL`).
  @spec fetch_run({module(), term(), String.t()}, String.t()) ::
          {:ok, Run.t()} | {:error, String.t()}
  def fetch_run(store, "baseline:" <> label), do: baseline_run(store, label)

  def fetch_run({module, state, spec}, id) do
    with :ok <- valid_run_id(id) do
      case module.get_run(state, id) do
        {:ok, run} -> {:ok, run}
        {:error, :not_found} -> {:error, "no run #{id} in #{spec}"}
        {:error, reason} -> {:error, "cannot read run #{id}: #{describe(reason)}"}
      end
    end
  end

  @doc false
  @spec baseline_run({module(), term(), String.t()}, String.t()) ::
          {:ok, Run.t()} | {:error, String.t()}
  def baseline_run({module, state, spec} = store, label) do
    with {:ok, label} <- label(label, "baseline label") do
      case module.get_baseline(state, label) do
        {:ok, %{run_id: id}} -> fetch_run(store, id)
        {:error, :not_found} -> {:error, "baseline #{inspect(label)} is not set in #{spec}"}
        {:error, reason} -> {:error, "cannot read baseline #{label}: #{describe(reason)}"}
      end
    end
  end

  defp valid_run_id(id) do
    case Store.validate_run_id(id) do
      :ok -> :ok
      {:error, _} -> {:error, "invalid run id #{inspect(id)}"}
    end
  end

  @doc false
  # The `:store` option of `Nous.Eval.run/2` and `Nous.Eval.rescore/3` for a
  # store this task opened: the runner looks judge calibrations up and
  # persists the run through the same handle. Passing the spec instead
  # would open the file a second time, and a second DuckDB handle in one
  # process does not see the first one's writes.
  @spec run_store({module(), term(), String.t()}) :: {:opened, module(), term()}
  def run_store({module, state, _spec}), do: {:opened, module, state}

  @doc false
  @spec put_baseline({module(), term(), String.t()}, String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def put_baseline({module, state, spec}, label, run_id) do
    with :ok <- valid_run_id(run_id) do
      case module.put_baseline(state, label, run_id) do
        {:ok, _state} -> {:ok, spec}
        {:error, :not_found} -> {:error, "no run #{run_id} in #{spec}"}
        {:error, reason} -> {:error, "cannot set baseline #{label}: #{describe(reason)}"}
      end
    end
  end

  # ── reports & exit codes ───────────────────────────────────────────────────

  @doc false
  # Renders one or more subjects into a single report string.
  @spec render([Run.t() | Compare.t()], atom()) :: String.t()
  def render(subjects, format) do
    subjects
    |> Enum.map(&Reporter.render(&1, format: format))
    |> Enum.intersperse("\n")
    |> IO.iodata_to_binary()
  end

  @doc false
  # Why a run cannot pass a gate on its own: aborted, budget exhausted, or
  # more scorer errors than tolerated. Each is an operational failure (exit
  # 2): its results are incomplete or untrustworthy, so it must not read as
  # a pass or a mere regression.
  @spec problems(Run.t(), float()) :: [String.t()]
  def problems(%Run{} = run, max_error_rate) do
    totals = Map.get(run.summary, "totals", %{})
    error_rate = totals["error_rate"]

    [
      run.status == :aborted &&
        "the run was aborted (#{Map.get(run.metadata, :abort_reason, "unknown reason")})",
      run.status == :budget_exhausted &&
        "the run budget was exhausted (#{exhausted(run)}); " <>
          "#{get_in(totals, ["verdicts", "none"]) || 0} samples did not run",
      totals["samples"] == 0 && "the run has no samples",
      (is_number(error_rate) and error_rate > max_error_rate) &&
        "scorer error rate #{Reporter.pct(error_rate)} exceeds --max-error-rate " <>
          Reporter.pct(max_error_rate)
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp exhausted(%Run{budget: %{exhausted: reason}}) when reason != nil, do: reason
  defp exhausted(_run), do: "a model-graded scorer had no budget left"

  @doc false
  # Computes the exit status (0 pass, 1 regression, 2 operational error),
  # operational problem messages, and human-readable meaning without I/O.
  @spec evaluate_exit(Run.t(), Compare.t() | nil, float()) :: {0..2, [String.t()], String.t()}
  def evaluate_exit(run, comparison, max_error_rate) do
    problems = problems(run, max_error_rate)

    compare_code =
      case comparison do
        nil -> 0
        %Compare{verdict: :pass} -> 0
        %Compare{verdict: :regression} -> 1
        %Compare{verdict: :error} -> 2
      end

    code = if problems == [], do: compare_code, else: 2
    {code, problems, meaning(code)}
  end

  defp meaning(0), do: "pass"
  defp meaning(1), do: "regression"
  defp meaning(2), do: "operational error"

  @doc false
  # Human text for the error terms of `Nous.Eval.run/2` and the stores.
  @spec describe(term()) :: String.t()
  def describe(message) when is_binary(message), do: message
  def describe(:no_cases), do: "no cases to run (check --split and --tag)"

  def describe({:unknown_price, model}),
    do:
      "budget refused: no known price for #{model}, so --budget-cost cannot be enforced " <>
        "(add it with config :nous, :model_prices)"

  def describe({:scorer_init_failed, module, reason}),
    do: "scorer #{inspect(module)} has invalid options: #{inspect(reason)}"

  def describe({:invalid_option, key, value}), do: "invalid #{key}: #{inspect(value)}"
  def describe({:unknown_options, keys}), do: "unknown options #{inspect(keys)}"
  def describe({:missing_cases, ids}), do: "the task no longer has cases #{Enum.join(ids, ", ")}"
  def describe({:store, reason}), do: "store error: #{describe(reason)}"

  def describe({:store_put_failed, reason, run}),
    do: "run #{run.id} finished but could not be stored: #{describe(reason)}"

  def describe({:dataset_changed, %{baseline: a, candidate: b}}),
    do:
      "the runs used different datasets (#{a} vs #{b}); " <>
        "pass --allow-dataset-change to compare their common cases"

  def describe(:trace_handler_detached), do: "the trace collector's handler is not attached"
  def describe(other), do: inspect(other)

  defp lookup(table, key, name) do
    case Map.fetch(table, key) do
      {:ok, value} ->
        {:ok, value}

      :error ->
        {:error,
         "unknown #{name} #{inspect(key)}; expected one of #{table |> Map.keys() |> Enum.sort() |> Enum.join(", ")}"}
    end
  end
end
