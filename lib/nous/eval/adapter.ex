defmodule Nous.Eval.Adapter do
  @moduledoc false

  # Only the built-in native adapters require an extra application. File and
  # user-configured stores keep their own initialization contract.
  @drivers %{
    Nous.Eval.Store.SQLite => {:exqlite, "~> 0.43"},
    Nous.Eval.Store.DuckDB => {:duckdbex, "~> 0.7"},
    Nous.Eval.Guard.Parquet => {:duckdbex, "~> 0.7"}
  }

  @spec ensure_started(module()) :: :ok | {:error, String.t()}
  def ensure_started(module) do
    case Map.fetch(@drivers, module) do
      {:ok, driver} -> start(module, driver)
      :error -> :ok
    end
  end

  defp start(module, {app, _version} = driver) do
    if Code.ensure_loaded?(module) do
      case Application.ensure_all_started(app) do
        {:ok, _} -> :ok
        {:error, {failed, reason}} -> {:error, "failed to start #{failed}: #{inspect(reason)}"}
      end
    else
      {:error,
       "#{inspect(module)} is not available. Add #{inspect(driver)} to your dependencies and recompile :nous."}
    end
  end
end
