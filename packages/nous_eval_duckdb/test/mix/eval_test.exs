defmodule Mix.Nous.DuckDBTest do
  # Mix.shell/1 is global.
  use ExUnit.Case, async: false

  @tag :duckdb
  @tag :tmp_dir
  @tag :capture_log
  test "eval and rescore share calibration with the DuckDB store", %{tmp_dir: dir} do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)

    Mix.Nous.EvalFixtures.calibrated_flow("duckdb:" <> Path.join(dir, "eval.duckdb"), dir)
  end
end
