defmodule Nous.Eval.Scorer do
  @moduledoc """
  Behaviour for eval scorers.

  A scorer turns one sample (`Nous.Eval.ScoreInput`) into one or more
  `Nous.Eval.Score`s, a skip, or an error:

    * `{:ok, score | [score]}` - a verdict
    * `{:skip, reason}` - the scorer does not apply to this sample; excluded
      from its metrics. A required scorer may only skip when declared
      `skippable: true`, otherwise the skip is an `:invalid_config` error
    * `{:error, %Nous.Eval.ScorerError{}}` - the instrument failed

  `init/1` runs once per eval run and validates options; unknown options
  are an error. Scorers run under a supervisor with a time limit: a raise
  or timeout becomes a `Nous.Eval.ScorerError` and never discards another
  scorer's result.

  `describe/1` (optional) returns the configuration that identifies the
  scorer in the run fingerprint (for an LLM judge: model, prompt hash,
  scale). `kind/0` (optional, default `:deterministic`) marks scorers that
  call a model as `:model_graded`. `option_keys/0` (optional) lists the
  options a dataset file (YAML/JSONL) may set; a scorer without it cannot be
  configured from a file. `init/1` must accept the string forms of its
  enum-valued options (`"superset"` for `:superset`), because file values
  are never turned into atoms.

  `content/0` (optional, default `:required`) declares whether the scorer
  reads content - the agent's input or output, messages, tool arguments or
  results, error text - or only the trace skeleton (ids, timings, tokens,
  cost, tool names and outcomes, guard verdicts). `Nous.Eval.Online` refuses
  to start a scorer that reads content under `redact: :drop_content`, where
  it would score empty values.

  ## Referencing scorers from dataset files

  YAML and JSONL name scorers by string, resolved with `resolve/2` through
  a fixed table of built-ins plus the application's own table:

      config :nous, :eval_scorers, %{"house_style" => MyApp.Eval.HouseStyle}

  An unknown name or option is an error; nothing in a file becomes an atom.
  """

  alias Nous.Eval.{Score, ScoreInput, ScorerError}
  alias Nous.Util

  @type result :: {:ok, Score.t() | [Score.t()]} | {:skip, String.t()} | {:error, ScorerError.t()}

  @callback id() :: String.t()
  @callback init(opts :: keyword()) :: {:ok, config :: term()} | {:error, term()}
  @callback score(ScoreInput.t(), config :: term()) :: result()
  @callback describe(config :: term()) :: map()
  @callback kind() :: :deterministic | :model_graded
  @callback option_keys() :: [atom()]
  @callback content() :: :required | :none

  @optional_callbacks [describe: 1, kind: 0, option_keys: 0, content: 0]

  defmodule Spec do
    @moduledoc """
    A scorer as declared on a task or case.

      * `:module` - the `Nous.Eval.Scorer` implementation
      * `:opts` - passed to `c:Nous.Eval.Scorer.init/1`
      * `:required` - a gate: the sample fails when it fails (default `true`)
      * `:weight` - weight in the soft group's mean when not required;
        `0` tracks the metric without affecting the verdict (default `1`)
      * `:skippable` - a required scorer may skip (default `false`)
    """

    @type t :: %__MODULE__{
            module: module(),
            opts: keyword(),
            required: boolean(),
            weight: number(),
            skippable: boolean()
          }

    @enforce_keys [:module]
    defstruct [:module, opts: [], required: true, weight: 1, skippable: false]
  end

  @doc """
  Resolves a scorer named in a dataset file into a `Spec`.

  `name` is looked up in the built-in table, then in
  `config :nous, :eval_scorers`. `opts` is the string-keyed map from the
  file: `"required"`, `"weight"` and `"skippable"` set the composition,
  every other key must be one of the scorer's `c:option_keys/0`. Option
  values are passed through unchanged; the scorer's `c:init/1` validates
  them.
  """
  @spec resolve(String.t(), map()) :: {:ok, Spec.t()} | {:error, String.t()}
  defdelegate resolve(name, opts \\ %{}), to: Nous.Eval.Scorer.Registry

  @doc false
  # Normalizes Elixir scorer declarations (task `scorers/0`, case `:scorers`)
  # into specs.
  @spec scorer_specs(term()) :: {:ok, [Spec.t()]} | {:error, String.t()}
  def scorer_specs(list) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn decl, {:ok, acc} ->
      case scorer_spec(decl) do
        {:ok, spec} -> {:cont, {:ok, [spec | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, specs} -> {:ok, Enum.reverse(specs)}
      error -> error
    end
  end

  def scorer_specs(other), do: {:error, "scorers must be a list, got #{inspect(other)}"}

  defp scorer_spec(%Spec{module: module} = spec) do
    with :ok <- check_scorer_module(module),
         :ok <- check_opts(module, spec.opts),
         :ok <- check_composition(module, Map.take(spec, [:required, :weight, :skippable])) do
      {:ok, spec}
    end
  end

  defp scorer_spec({module, opts}) when is_atom(module) and is_list(opts) do
    with :ok <- check_scorer_module(module),
         :ok <- check_opts(module, opts) do
      {composition, scorer_opts} = Keyword.split(opts, [:required, :weight, :skippable])

      with :ok <- check_composition(module, composition) do
        {:ok, struct!(Spec, [module: module, opts: scorer_opts] ++ composition)}
      end
    end
  end

  defp scorer_spec(module) when is_atom(module) and module not in [nil, true, false],
    do: scorer_spec({module, []})

  defp scorer_spec(other) do
    {:error,
     "a scorer is a module, {module, opts} or %Nous.Eval.Scorer.Spec{}, got #{inspect(other)}"}
  end

  defp check_scorer_module(module) when is_atom(module) do
    if Util.exports?(module, :init, 1) and Util.exports?(module, :score, 2) do
      :ok
    else
      {:error, "#{inspect(module)} is not a Nous.Eval.Scorer (needs init/1 and score/2)"}
    end
  end

  defp check_scorer_module(other), do: {:error, "scorer module expected, got #{inspect(other)}"}

  defp check_opts(module, opts) do
    if Keyword.keyword?(opts),
      do: :ok,
      else: {:error, "scorer #{inspect(module)}: options must be a keyword list"}
  end

  defp check_composition(module, composition) do
    Enum.reduce_while(composition, :ok, fn
      {key, value}, :ok when key in [:required, :skippable] and is_boolean(value) ->
        {:cont, :ok}

      {:weight, value}, :ok when is_number(value) and value >= 0 ->
        {:cont, :ok}

      {key, value}, :ok ->
        {:halt, {:error, "scorer #{inspect(module)}: invalid #{key} #{inspect(value)}"}}
    end)
  end
end
