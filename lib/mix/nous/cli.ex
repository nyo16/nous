defmodule Mix.Nous.CLI do
  @moduledoc false
  # Shared Mix CLI plumbing for all `mix nous.*` tasks: argument parsing,
  # minimal application startup (`app.config` + `:nous`, with explicit
  # `--start-app` opt-in), store lifecycle (`with_store/2` closing SQLite and
  # DuckDB handles in `after`), formatting, `Mix.shell()` I/O and exit codes.
  #
  # Nothing here turns command-line text into a new atom. Switch names go
  # through `OptionParser`'s `:strict` list (unknown switches stay strings),
  # and formats, stores, splits and metrics go through literal lookup tables.

  alias Nous.Errors.ProfileError
  alias Nous.Eval.CLI, as: EvalCLI
  alias Nous.Eval.Compare
  alias Nous.Eval.Profiles.CLI, as: ProfilesCLI
  alias Nous.Eval.Run

  @default_store "file:.nous/eval"

  @stores %{
    "file" => {Nous.Eval.Store.File, :root, nil},
    "sqlite" => {Nous.Eval.Store.SQLite, :path, :exqlite},
    "duckdb" => {Nous.Eval.Store.DuckDB, :path, :duckdbex}
  }

  @formats %{"console" => :console, "markdown" => :markdown, "json" => :json}

  @type store_handle :: {module(), term(), String.t()}
  @type task_result :: :ok | {:ok, 0..2} | {:fail, String.t()} | {:error, String.t()}

  @doc false
  @spec default_store() :: String.t()
  def default_store, do: @default_store

  # ── startup & lifecycle ────────────────────────────────────────────────────

  @doc false
  # Starts only what Nous Mix tasks need: `app.config` + `:nous` (and any
  # requested optional apps when installed). Only starts the full host
  # application supervision tree (`app.start` — which binds endpoints, starts
  # Oban queues, and boots background workers) when explicitly requested via
  # `start_app: true` (`--start-app`).
  def ensure_started(opts \\ []) do
    if Keyword.get(opts, :start_app, false) do
      Mix.Task.run("app.start")
      :ok
    else
      Mix.Task.run("app.config")

      with :ok <- ensure_app_started(:nous) do
        ensure_optional_apps(Keyword.get(opts, :optional_apps, []))
      end
    end
  end

  @doc false
  # Returns the optional OTP apps required by a store spec, if any.
  @spec store_apps(String.t() | nil) :: [atom()]
  def store_apps(nil), do: []

  def store_apps(spec) when is_binary(spec) do
    case String.split(spec, ":", parts: 2) do
      [kind, _] ->
        case Map.get(@stores, kind) do
          {_module, _key, app} when is_atom(app) and not is_nil(app) -> [app]
          _ -> []
        end

      _ ->
        []
    end
  end

  defp ensure_app_started(app) do
    case Application.ensure_all_started(app) do
      {:ok, _started} -> :ok
      {:error, {failed, reason}} -> {:error, "failed to start #{failed}: #{inspect(reason)}"}
    end
  end

  defp ensure_optional_apps(apps) do
    Enum.reduce_while(apps, :ok, fn app, :ok ->
      case ensure_optional_app(app) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp ensure_optional_app(app) do
    case Application.load(app) do
      :ok -> ensure_app_started(app)
      {:error, {:already_loaded, ^app}} -> ensure_app_started(app)
      {:error, _} -> :ok
    end
  end

  # ── shell I/O & exit handling ──────────────────────────────────────────────

  @doc false
  @spec info(String.t()) :: :ok
  def info(message), do: Mix.shell().info(message)

  @doc false
  @spec error(String.t()) :: :ok
  def error(message), do: Mix.shell().error(message)

  @doc false
  # Ends a task: `:ok` and `{:ok, 0}` return `:ok`, `{:ok, 1 | 2}` exits with
  # that code, `{:fail, msg}` prints to stderr and exits 1, and `{:error, msg}`
  # prints to stderr and exits 2.
  @spec finish(String.t(), task_result()) :: :ok
  def finish(_task, :ok), do: :ok
  def finish(_task, {:ok, 0}), do: :ok
  def finish(_task, {:ok, code}) when code in [1, 2], do: exit({:shutdown, code})

  def finish(task, {:fail, message}) do
    error("mix #{task}: " <> message)
    exit({:shutdown, 1})
  end

  def finish(task, {:error, message}) do
    error("mix #{task}: " <> message)
    exit({:shutdown, 2})
  end

  @doc false
  @spec run(String.t(), (-> task_result())) :: :ok
  def run(task, fun) when is_binary(task) and is_function(fun, 0) do
    finish(task, fun.())
  end

  @doc false
  # Runs a task callback, handling `--help`/`-h` immediately without booting
  # any OTP applications.
  @spec run(String.t(), [String.t()], (-> task_result())) :: :ok
  def run(task, argv, fun) when is_binary(task) and is_list(argv) and is_function(fun, 0) do
    if help_requested?(argv) do
      print_help(task)
      :ok
    else
      finish(task, fun.())
    end
  end

  defp print_help(task) do
    doc =
      case Mix.Task.get(task) do
        nil -> nil
        mod -> Mix.Task.moduledoc(mod) || Mix.Task.shortdoc(mod)
      end

    header = "mix #{task}"
    info(if is_binary(doc) and doc != "", do: "#{header}\n\n#{doc}", else: header)
  end

  @boolean_switches ~w(--start-app --list --allow-dataset-change)

  defp help_requested?(argv) do
    argv
    |> Enum.take_while(&(&1 != "--"))
    |> scan_help(false)
  end

  defp scan_help([], _expecting_value?), do: false
  defp scan_help([_val | rest], true), do: scan_help(rest, false)
  defp scan_help([flag | _rest], false) when flag in ["--help", "-h"], do: true

  defp scan_help([token | rest], false) do
    expecting_value? =
      String.starts_with?(token, "-") and
        token != "-" and
        not String.contains?(token, "=") and
        not String.starts_with?(token, "--no-") and
        token not in @boolean_switches

    scan_help(rest, expecting_value?)
  end

  # ── argument parsing ───────────────────────────────────────────────────────

  @doc false
  @spec parse([String.t()], keyword()) :: {:ok, keyword(), [String.t()]} | {:error, String.t()}
  def parse(argv, switches) do
    case OptionParser.parse(argv, strict: switches) do
      {opts, args, []} ->
        {:ok, opts, args}

      {_opts, _args, [{switch, nil} | _]} ->
        {:error, "invalid option #{switch}"}

      {_opts, _args, [{switch, value} | _]} ->
        {:error, "invalid value #{inspect(value)} for #{switch}"}
    end
  end

  @doc false
  @spec parse([String.t()], keyword(), non_neg_integer() | Range.t()) ::
          {:ok, keyword(), [String.t()]} | {:error, String.t()}
  def parse(argv, switches, positional) do
    with {:ok, opts, args} <- parse(argv, switches) do
      if positional?(length(args), positional) do
        {:ok, opts, args}
      else
        {:error, "expected #{positional_text(positional)}, got #{inspect(args)}"}
      end
    end
  end

  defp positional?(n, %Range{} = range), do: n in range
  defp positional?(n, count), do: n == count

  defp positional_text(%Range{first: a, last: b}), do: "#{a} to #{b} arguments"
  defp positional_text(1), do: "1 argument"
  defp positional_text(n), do: "#{n} arguments"

  @doc false
  @spec required(term(), String.t()) :: {:ok, term()} | {:error, String.t()}
  def required(nil, label), do: {:error, "missing #{label}"}
  def required(value, _label), do: {:ok, value}

  @doc false
  @spec format(String.t() | nil, keyword()) :: {:ok, atom()} | {:error, String.t()}
  def format(name, opts \\ [])

  def format(nil, opts) do
    {:ok, Keyword.get(opts, :default, :console)}
  end

  def format(name, opts) when is_binary(name) do
    table =
      case Keyword.get(opts, :only) do
        nil -> @formats
        allowed -> Map.take(@formats, allowed)
      end

    lookup(table, name, Keyword.get(opts, :flag, "format"))
  end

  @doc false
  @spec lookup(map(), String.t(), String.t()) :: {:ok, term()} | {:error, String.t()}
  def lookup(table, key, name) do
    case Map.fetch(table, key) do
      {:ok, value} ->
        {:ok, value}

      :error ->
        expected = table |> Map.keys() |> Enum.sort() |> Enum.join(", ")
        {:error, "unknown #{name} #{inspect(key)}; expected one of #{expected}"}
    end
  end

  # ── stores ─────────────────────────────────────────────────────────────────

  @doc false
  # `file:DIR`, `sqlite:PATH` or `duckdb:PATH` → `{module, init_opts}`,
  # without opening the store.
  @spec store_spec(String.t()) :: {:ok, {module(), keyword()}} | {:error, String.t()}
  def store_spec(spec) when is_binary(spec) do
    with [kind, location] when location != "" <- String.split(spec, ":", parts: 2),
         {:ok, {module, key, _app}} <- lookup(@stores, kind, "store kind") do
      {:ok, {module, [{key, location}]}}
    else
      {:error, _} = error ->
        error

      _ ->
        {:error,
         "invalid --store #{inspect(spec)}: expected file:DIR, sqlite:PATH or duckdb:PATH"}
    end
  end

  @doc false
  @spec open_store(String.t() | nil) :: {:ok, store_handle()} | {:error, String.t()}
  def open_store(nil), do: {:error, "missing --store SPEC"}

  def open_store(spec) when is_binary(spec) do
    with {:ok, {module, init_opts}} <- store_spec(spec),
         :ok <- ensure_optional_apps(store_apps(spec)) do
      case module.init(init_opts) do
        {:ok, state} -> {:ok, {module, state, spec}}
        {:error, reason} -> {:error, "cannot open store #{spec}: #{describe(reason)}"}
      end
    end
  end

  @doc false
  @spec close_store(module(), term()) :: :ok
  def close_store(module, state) do
    if Code.ensure_loaded?(module) and function_exported?(module, :close, 1) do
      module.close(state)
    end

    :ok
  end

  @doc false
  @spec with_store(String.t() | nil, (store_handle() -> result)) ::
          result | {:error, String.t()}
        when result: var
  def with_store(spec, fun) when is_function(fun, 1) do
    with {:ok, {module, state, _spec} = store} <- open_store(spec || @default_store) do
      try do
        fun.(store)
      after
        close_store(module, state)
      end
    end
  end

  @doc false
  @spec with_optional_store(String.t() | nil, (store_handle() | nil -> result)) ::
          result | {:error, String.t()}
        when result: var
  def with_optional_store(nil, fun) when is_function(fun, 1), do: fun.(nil)
  def with_optional_store(spec, fun) when is_function(fun, 1), do: with_store(spec, fun)

  # ── eval reports & baselines ───────────────────────────────────────────────

  @doc false
  @spec stored(store_handle(), Run.t()) :: :ok
  def stored({_module, _state, spec}, run), do: info("Stored run #{run.id} in #{spec}")

  @doc false
  @spec set_baseline(store_handle(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def set_baseline(store, label, run_id) do
    with {:ok, spec} <- EvalCLI.put_baseline(store, label, run_id) do
      info("Baseline #{label} -> #{run_id} (#{spec})")
    end
  end

  @doc false
  @spec emit([Run.t() | Compare.t()], atom(), String.t() | nil) :: :ok | {:error, String.t()}
  def emit(subjects, format, path) do
    text = EvalCLI.render(subjects, format)

    case path do
      nil ->
        info(text)

      path ->
        case File.write(path, text) do
          :ok -> info("Wrote the report to #{path}")
          {:error, reason} -> {:error, "cannot write #{path}: #{:file.format_error(reason)}"}
        end
    end
  end

  @doc false
  @spec exit_code(Run.t(), Compare.t() | nil, float()) :: 0..2
  def exit_code(run, comparison, max_error_rate) do
    {code, problems, meaning} = EvalCLI.evaluate_exit(run, comparison, max_error_rate)
    Enum.each(problems, &error("Operational error: " <> &1))
    info("Exit status #{code} (#{meaning})")
    code
  end

  # ── unified error formatting ───────────────────────────────────────────────

  @doc false
  @spec describe(term()) :: String.t()
  def describe(%ProfileError{} = error), do: ProfilesCLI.describe(error)
  def describe(:not_found), do: ProfilesCLI.describe(:not_found)
  def describe({:unsupported, _} = reason), do: ProfilesCLI.describe(reason)
  def describe({:corrupt_profile, _} = reason), do: ProfilesCLI.describe(reason)
  def describe({:name_conflict, _} = reason), do: ProfilesCLI.describe(reason)
  def describe(reason), do: EvalCLI.describe(reason)

  # ── pure domain delegates ──────────────────────────────────────────────────

  @doc false
  defdelegate task_module(name), to: EvalCLI

  @doc false
  defdelegate splits(text), to: EvalCLI

  @doc false
  defdelegate budget(opts), to: EvalCLI

  @doc false
  defdelegate tags(opts), to: EvalCLI

  @doc false
  defdelegate gate(opts), to: EvalCLI

  @doc false
  defdelegate label(label, flag), to: EvalCLI

  @doc false
  defdelegate fetch_run(store, ref), to: EvalCLI

  @doc false
  defdelegate baseline_run(store, label), to: EvalCLI

  @doc false
  defdelegate run_store(store), to: EvalCLI

  @doc false
  defdelegate problems(run, max_error_rate), to: EvalCLI

  @doc false
  defdelegate agent(spec), to: ProfilesCLI

  @doc false
  defdelegate parse_ref(text), to: ProfilesCLI

  @doc false
  defdelegate ref_text(ref), to: ProfilesCLI

  @doc false
  defdelegate load_profile(arg, store), to: ProfilesCLI, as: :load

  @doc false
  defdelegate fetch_profile(store, ref), to: ProfilesCLI, as: :fetch

  @doc false
  defdelegate default_out(path), to: ProfilesCLI

  @doc false
  defdelegate write_profile(path, profile), to: ProfilesCLI, as: :write

  @doc false
  defdelegate short(id), to: ProfilesCLI
end
