defmodule Mix.Tasks.Nous.Optimize do
  @shortdoc "Optimizes an agent's instructions and tool descriptions into a Nous.Profile"

  @moduledoc """
  Runs `Nous.Eval.Optimizer` on an eval task and prints the profile report.

      mix nous.optimize --task MyApp.Evals.Support --reflector openai:gpt-4o \\
        --budget-cost 5 --components instructions,tool:search_orders \\
        --store file:.nous/eval --name support_agent --out priv/profiles/candidate.json

  The task's cases need train, val and test splits (see `Nous.Eval.Dataset`).
  The search uses train (reflection) and val (selection); test decides once
  whether the best candidate is accepted. Nothing is deployed: an accepted
  profile is written to `--out` and, with `--store`, stored under `--name`;
  promote it with `mix nous.profile.promote`.

  ## Options

    * `--task MODULE` - the eval task (`use Nous.Eval`) (required)
    * `--reflector MODEL` - the model that proposes new text (required)
    * `--strategy gepa|opro` - default `gepa`
    * `--components KEYS` - comma-separated component keys (default: the
      instructions and every app tool description)
    * `--budget-cost USD`, `--budget-tokens N`, `--budget-calls N` - the
      optimization budget; at least one is required (`--budget-calls` caps
      samples run)
    * `--max-steps N` - search steps (default 20)
    * `--k N` - samples per case (default 3)
    * `--seed N` - default 0
    * `--feedback diagnostic|with_expected` - what the reflector sees
      (default `diagnostic`; `with_expected` adds train cases' expected
      values and is recorded in the profile's provenance)
    * `--store SPEC` - `file:DIR`, `sqlite:PATH` or `duckdb:PATH`, to store
      an accepted profile
    * `--name NAME` - the profile name
    * `--out PATH` - write the accepted profile (canonical JSON)
    * `--format console|markdown` - the report format (default `console`)
    * `--start-app` - start the full host application supervision tree
      (`app.start`) instead of only `:nous` (use when task `setup/1` needs
      host processes such as a Repo or Endpoint)

  ## Exit status

    * `0` - a profile was accepted
    * `1` - the optimization ran and no profile was accepted
    * `2` - an operational error: bad arguments, an unknown task or model
      price, a budget too small for the seed evaluations, a failed write
  """

  use Mix.Task

  alias Mix.Nous.CLI
  alias Nous.Eval.Optimizer
  alias Nous.Eval.Optimizer.Result
  alias Nous.Eval.ProfileReport

  @switches [
    task: :string,
    reflector: :string,
    strategy: :string,
    components: :string,
    budget_cost: :float,
    budget_tokens: :integer,
    budget_calls: :integer,
    max_steps: :integer,
    k: :integer,
    seed: :integer,
    feedback: :string,
    store: :string,
    name: :string,
    out: :string,
    format: :string,
    start_app: :boolean
  ]

  @strategies %{"gepa" => :gepa, "opro" => :opro}
  @feedback %{"diagnostic" => :diagnostic, "with_expected" => :with_expected}

  @impl Mix.Task
  def run(argv) do
    CLI.run("nous.optimize", argv, fn -> execute(argv) end)
  end

  defp execute(argv) do
    with {:ok, opts, []} <- CLI.parse(argv, @switches),
         {:ok, task_name} <- CLI.required(opts[:task], "--task MODULE"),
         {:ok, reflector} <- CLI.required(opts[:reflector], "--reflector MODEL"),
         {:ok, strategy} <- CLI.lookup(@strategies, opts[:strategy] || "gepa", "--strategy"),
         {:ok, feedback} <- CLI.lookup(@feedback, opts[:feedback] || "diagnostic", "--feedback"),
         {:ok, format} <- CLI.format(opts[:format], only: ["console", "markdown"]),
         {:ok, budget} <- budget(opts),
         {:ok, store} <- store(opts[:store]),
         :ok <-
           CLI.ensure_started(
             start_app: opts[:start_app] == true,
             optional_apps: CLI.store_apps(opts[:store])
           ),
         {:ok, task} <- CLI.task_module(task_name) do
      optimizer_opts =
        [
          reflector: reflector,
          strategy: strategy,
          feedback: feedback,
          budget: budget,
          components: components(opts[:components]),
          max_steps: opts[:max_steps],
          k: opts[:k],
          seed: opts[:seed],
          store: store,
          name: opts[:name]
        ]
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)

      case Optimizer.run(task, optimizer_opts) do
        {:ok, %Result{} = result} -> finish(result, format, opts[:out])
        {:error, reason} -> {:error, describe(reason)}
      end
    else
      {:ok, _opts, args} -> {:error, "unexpected arguments #{inspect(args)}"}
      {:error, message} -> {:error, message}
    end
  end

  defp finish(result, format, out) do
    if result.report, do: CLI.info(ProfileReport.render(result.report, format: format))

    CLI.info("Verdict: #{result.verdict}")
    Enum.each(result.reasons, &CLI.info("  - " <> &1))

    CLI.info(
      "Steps: #{result.steps} (#{inspect(result.stop_reason)}), " <>
        "candidates: #{length(result.candidates)}, rejected proposals: #{length(result.rejections)}"
    )

    with :ok <- write(result, out) do
      {:ok, if(result.verdict == :accepted, do: 0, else: 1)}
    end
  end

  defp write(%Result{verdict: :accepted, profile: profile}, path) when is_binary(path) do
    case File.write(path, Nous.Profile.encode(profile)) do
      :ok ->
        CLI.info("Profile written to #{path}")
        :ok

      {:error, reason} ->
        {:error, "cannot write #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp write(_result, _path), do: :ok

  defp budget(opts) do
    case [
           max_cost: opts[:budget_cost],
           max_tokens: opts[:budget_tokens],
           max_metric_calls: opts[:budget_calls]
         ]
         |> Enum.reject(fn {_key, value} -> is_nil(value) end) do
      [] -> {:error, "a budget is required: --budget-cost, --budget-tokens or --budget-calls"}
      budget -> {:ok, budget}
    end
  end

  defp store(nil), do: {:ok, nil}
  defp store(spec), do: CLI.store_spec(spec)

  defp components(nil), do: nil

  defp components(text) do
    case text
         |> String.split(",", trim: true)
         |> Enum.map(&String.trim/1)
         |> Enum.reject(&(&1 == "")) do
      [] -> nil
      keys -> keys
    end
  end

  defp describe({:budget_too_small, details}),
    do: "the budget cannot cover the seed's evaluations: #{inspect(details)}"

  defp describe({:missing_split, split}),
    do: "the task has no #{split} cases (every case needs a split)"

  defp describe({:unknown_components, keys}), do: "unknown components #{Enum.join(keys, ", ")}"
  defp describe(:no_components), do: "the agent has no text a profile can change"
  defp describe(reason), do: CLI.describe(reason)
end
