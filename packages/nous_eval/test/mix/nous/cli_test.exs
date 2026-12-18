defmodule Mix.Nous.CLITest do
  # async: false because Mix.shell is global process-router state.
  use ExUnit.Case, async: false

  alias Mix.Nous.CLI

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    :ok
  end

  defp drain_info do
    Stream.repeatedly(fn ->
      receive do: ({:mix_shell, :info, [line]} -> line), after: (0 -> nil)
    end)
    |> Enum.take_while(& &1)
  end

  describe "store_spec/1 and open_store/1" do
    test "parses valid file, sqlite, and duckdb store specs" do
      assert {:ok, {Nous.Eval.Store.File, [root: "/tmp/eval"]}} = CLI.store_spec("file:/tmp/eval")

      assert {:ok, {Nous.Eval.Store.SQLite, [path: "eval.sqlite"]}} =
               CLI.store_spec("sqlite:eval.sqlite")

      assert {:ok, {Nous.Eval.Store.DuckDB, [path: "eval.duckdb"]}} =
               CLI.store_spec("duckdb:eval.duckdb")
    end

    test "rejects malformed store specs and open_store(nil)" do
      assert {:error, msg} = CLI.store_spec("no_colon")
      assert msg =~ "invalid --store"

      assert {:error, empty_msg} = CLI.store_spec("file:")
      assert empty_msg =~ "invalid --store"

      assert {:error, unknown_msg} = CLI.store_spec("postgres://localhost/db")
      assert unknown_msg =~ "unknown store kind"

      assert {:error, "missing --store SPEC"} = CLI.open_store(nil)
    end
  end

  describe "run/3 help detection" do
    test "prints help without running callback when --help or -h appears before --" do
      for argv <- [
            ["--help"],
            ["-h"],
            ["--store", "file:x", "--help"],
            ["--store=file:x", "-h"],
            ["--start-app", "--help"],
            ["--no-start-app", "-h"],
            ["suite.exs", "--help"]
          ] do
        called = :atomics.new(1, [])

        assert :ok =
                 CLI.run("nous.eval", argv, fn ->
                   :atomics.put(called, 1, 1)
                   :ok
                 end)

        assert :atomics.get(called, 1) == 0
        assert Enum.any?(drain_info(), &(&1 =~ "mix nous.eval"))
      end
    end

    test "runs callback when --help or -h appears after -- or as a switch value" do
      for argv <- [
            ["--", "--help"],
            ["--", "-h"],
            ["--store", "-h"],
            ["--filter", "--help"],
            ["-s", "-h"]
          ] do
        called = :atomics.new(1, [])

        assert :ok =
                 CLI.run("nous.eval", argv, fn ->
                   :atomics.put(called, 1, 1)
                   :ok
                 end)

        assert :atomics.get(called, 1) == 1
        assert drain_info() == []
      end
    end
  end

  describe "with_store/2 cleanup" do
    @tag :tmp_dir
    test "propagates exceptions while still closing the opened store in after", %{tmp_dir: dir} do
      spec = "file:#{Path.join(dir, "store")}"

      assert_raise RuntimeError, "boom inside callback", fn ->
        CLI.with_store(spec, fn {Nous.Eval.Store.File, _state, ^spec} ->
          raise "boom inside callback"
        end)
      end
    end
  end
end
