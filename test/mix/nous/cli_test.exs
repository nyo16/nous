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

    if Code.ensure_loaded?(Exqlite) do
      @tag :tmp_dir
      test "closes SQLite handle even when with_store/2 callback raises", %{tmp_dir: dir} do
        db_path = Path.join(dir, "cli_cleanup.sqlite")
        spec = "sqlite:#{db_path}"
        parent = self()

        assert_raise RuntimeError, "sqlite boom", fn ->
          CLI.with_store(spec, fn {Nous.Eval.Store.SQLite, state, ^spec} ->
            send(parent, {:opened_state, state})
            raise "sqlite boom"
          end)
        end

        assert_received {:opened_state, state}
        # Re-opening the same DB succeeds cleanly and the closed handle cannot be reused.
        assert {:ok, fresh} = Nous.Eval.Store.SQLite.init(path: db_path)
        assert :ok = Nous.Eval.Store.SQLite.close(fresh)
        assert {:error, _} = Nous.Eval.Store.SQLite.list_runs(state, [])
      end
    end
  end
end
