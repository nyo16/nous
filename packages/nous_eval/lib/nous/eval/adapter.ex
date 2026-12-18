defmodule Nous.Eval.Adapter do
  @moduledoc false

  # Only the built-in native adapters require an extra application. File and
  # user-configured stores keep their own initialization contract.
  @apps %{
    Nous.Eval.Store.SQLite => :nous_eval_sqlite,
    Nous.Eval.Store.DuckDB => :nous_eval_duckdb,
    Nous.Eval.Guard.Parquet => :nous_eval_duckdb
  }

  @spec ensure_started(module()) :: :ok | {:error, String.t()}
  def ensure_started(module) do
    case Map.fetch(@apps, module) do
      {:ok, app} -> start(module, app)
      :error -> :ok
    end
  end

  defp start(module, app) do
    if Code.ensure_loaded?(module) do
      case Application.ensure_all_started(app) do
        {:ok, _} -> :ok
        {:error, {failed, reason}} -> {:error, "failed to start #{failed}: #{inspect(reason)}"}
      end
    else
      {:error,
       "#{inspect(module)} is not available. Add {#{inspect(app)}, \"~> 0.23.0\"} to your dependencies."}
    end
  end
end
