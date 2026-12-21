defmodule Mix.Tasks.Nous.Eval.Decision do
  @shortdoc "Compare saved choices, review workload and feasible cutoffs offline"
  @moduledoc """
  Replay decision recordings from `Nous.Eval.Decision.save/2`. This command
  never calls a provider, executes application policies or boots the host app.

      mix nous.eval.decision --demo
      mix nous.eval.decision before.json after.json --threshold 0.9 --format json
      mix nous.eval.decision run.json --baseline-threshold 0.8 --threshold 0.9
      mix nous.eval.decision --demo --calibrate --max-reviews 2 --max-wrong 0

  With one file, compare policies on the same observations. With two, compare
  the same case IDs and inputs, even if the questions were worded differently.
  `--demo` uses two synthetic ticket recordings, not a provider benchmark.

    * `--signal probability|confidence|margin` — winning probability (default),
      reported confidence, or the gap between the two highest probabilities.
    * `--threshold F` and `--operator gt|gte` — candidate cutoff (default `> 0.9`).
      The baseline uses the same rule unless `--baseline-threshold` or
      `--baseline-operator` is supplied. Labels are actions; use the Elixir
      API for custom label-to-action mappings.
    * `--split preview|tune|holdout` — required for a mixed-split comparison.
    * `--max-reviews N`, `--max-wrong N`, `--max-error-rate F`, `--max-p95-us N`,
      `--max-cost-nusd N` — gate the candidate. Passing requires independently
      labelled and covered holdout cases and an explicit error-rate target.
    * `--calibrate` — instead of comparing, search every attainable cutoff of
      one file (or the demo candidate), on tune cases only. Requires both
      `--max-reviews` and `--max-wrong`. Never auto-applies the result.
    * `--format console|json` — default console. JSON includes individual cases.

  Exit 0: preview completed, holdout passed, or a feasible tune cutoff exists.
  Exit 1: a limit was exceeded or no feasible cutoff exists. Exit 2: invalid
  input or insufficient evidence for a requested gate. Preview and tuning
  results are not certification.
  """
  use Mix.Task

  alias Mix.Nous.CLI
  alias Nous.Eval.Decision
  alias Nous.Eval.Decision.{Demo, Policy, Recording}

  @limits [:max_reviews, :max_wrong, :max_error_rate, :max_p95_us, :max_cost_nusd]
  @switches [
    demo: :boolean,
    calibrate: :boolean,
    format: :string,
    signal: :string,
    threshold: :float,
    operator: :string,
    baseline_threshold: :float,
    baseline_operator: :string,
    max_reviews: :integer,
    max_wrong: :integer,
    max_error_rate: :float,
    max_p95_us: :integer,
    max_cost_nusd: :integer,
    split: :string
  ]

  @impl true
  def run(argv), do: CLI.run("nous.eval.decision", argv, fn -> execute(argv) end)

  defp execute(argv) do
    with {:ok, opts, paths} <- CLI.parse(argv, @switches),
         {:ok, format} <- choice(opts[:format] || "console", [:console, :json], "format"),
         {:ok, signal} <-
           choice(opts[:signal] || "probability", [:probability, :confidence, :margin], "signal"),
         {:ok, left, right} <- inputs(paths, opts),
         {:ok, report} <- evaluate(left, right, signal, opts) do
      CLI.info(if format == :json, do: JSON.encode!(report), else: Decision.render(report))
      {:ok, exit_code(report)}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp inputs(paths, opts) do
    case {opts[:demo], paths} do
      {true, []} ->
        {a, b} = Demo.recordings()
        {:ok, a, b}

      {true, _} ->
        {:error, "--demo does not take files"}

      {_, [path]} ->
        with {:ok, run} <- read(path), do: {:ok, run, run}

      {_, [left, right]} ->
        if opts[:calibrate] do
          {:error, "--calibrate expects one recording"}
        else
          load = &Recording.load_for_comparison/1
          with {:ok, a} <- read(left, load), {:ok, b} <- read(right, load), do: {:ok, a, b}
        end

      _ ->
        {:error, "expected --demo, one recording, or BASELINE.json CANDIDATE.json"}
    end
  end

  defp read(path, load \\ &Decision.load/1) do
    case load.(path) do
      {:ok, _} = ok -> ok
      {:error, reason} -> {:error, "cannot read #{inspect(path)}: #{inspect(reason)}"}
    end
  end

  defp evaluate(a, b, signal, opts) do
    if opts[:calibrate] do
      calibrate(b, signal, opts)
    else
      threshold = Keyword.get(opts, :threshold, 0.9)
      operator = Keyword.get(opts, :operator, "gt")

      with {:ok, baseline} <-
             policy(
               a,
               signal,
               opts[:baseline_threshold] || threshold,
               opts[:baseline_operator] || operator
             ),
           {:ok, candidate} <- policy(b, signal, threshold, operator) do
        Decision.compare(
          a,
          b,
          [baseline: baseline, candidate: candidate] ++ Keyword.take(opts, [:split | @limits])
        )
      end
    end
  end

  defp calibrate(run, signal, opts) do
    limits = Keyword.take(opts, [:max_reviews, :max_wrong])

    cond do
      is_nil(limits[:max_reviews]) or is_nil(limits[:max_wrong]) ->
        {:error, "--calibrate requires --max-reviews and --max-wrong"}

      Keyword.drop(opts, [:demo, :calibrate, :format, :signal, :max_reviews, :max_wrong]) != [] ->
        {:error,
         "--calibrate searches tune cases only; use review and wrong limits, not fixed cutoffs or gates"}

      true ->
        Decision.calibrate(run, Policy.new(run["question"], signal: signal, threshold: 0), limits)
    end
  end

  defp policy(run, signal, threshold, operator) when threshold >= 0 and threshold <= 1 do
    with {:ok, op} <- choice(operator, [:gt, :gte], "operator") do
      {:ok, Policy.new(run["question"], signal: signal, operator: op, threshold: threshold)}
    end
  end

  defp policy(_, _, _, _), do: {:error, "threshold must be in [0, 1]"}

  defp choice(value, choices, name) do
    case Enum.find(choices, &(Atom.to_string(&1) == value)) do
      nil -> {:error, "invalid #{name}: expected #{Enum.join(choices, ", ")}"}
      choice -> {:ok, choice}
    end
  end

  defp exit_code(%{gate: %{status: :reject}}), do: 1
  defp exit_code(%{gate: %{status: :insufficient_evidence}}), do: 2
  defp exit_code(%{feasible: false}), do: 1
  defp exit_code(_), do: 0
end
