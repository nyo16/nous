defmodule Mix.Nous.SQLiteTest do
  # Mix.shell/1 is global.
  use ExUnit.Case, async: false

  import Mix.Nous.EvalFixtures, only: [install_judge: 0, run_task: 2, write_cases: 2]

  alias Mix.Nous.CLI
  alias Mix.Tasks.Nous.Eval.Judge.Calibrate
  alias Mix.Tasks.Nous.Profile.{Check, Diff, Promote}
  alias Nous.Eval.Codec
  alias Nous.Eval.Scorers.Judge
  alias Nous.Eval.Store.SQLite
  alias Nous.Profile
  alias NousTest.ProfileFixtures, as: F

  @moduletag :sqlite
  @moduletag :tmp_dir
  @moduletag :capture_log

  @judge "openai:judge-model-2026-01-01"

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)
    :ok
  end

  test "closes SQLite handle even when with_store/2 callback raises", %{tmp_dir: dir} do
    db_path = Path.join(dir, "cli_cleanup.sqlite")
    spec = "sqlite:#{db_path}"

    assert_raise RuntimeError, "sqlite boom", fn ->
      CLI.with_store(spec, fn {SQLite, state, ^spec} ->
        send(self(), {:opened_state, state})
        raise "sqlite boom"
      end)
    end

    assert_received {:opened_state, state}
    assert {:ok, fresh} = SQLite.init(path: db_path)
    assert :ok = SQLite.close(fresh)
    assert {:error, _} = SQLite.list_runs(state, [])
  end

  test "a Likert judge with a rubric file, JSON output and an SQLite store", %{tmp_dir: dir} do
    install_judge()

    dataset =
      write_cases(dir, [
        {"1", "1", "holdout"},
        {"2", "3", "holdout"},
        {"3", "3", "holdout"},
        {"1", "2", "holdout"},
        {"3", "3", "holdout"}
      ])

    rubric = Path.join(dir, "rubric.md")
    File.write!(rubric, "Score how completely the answer resolves the question.")
    db = Path.join(dir, "eval.sqlite3")

    Calibrate.run([
      "--judge",
      @judge,
      "--dataset",
      dataset,
      "--scale",
      "likert:1:3",
      "--threshold",
      "0.5",
      "--rubric-file",
      rubric,
      "--seed",
      "11",
      "--store",
      "sqlite:" <> db,
      "--format",
      "json"
    ])

    assert_received {:mix_shell, :info, [json]}
    refute_received {:mix_shell, :info, _}
    assert {:ok, printed} = Codec.decode_calibration_json(json)
    assert printed.kappa_kind == :quadratic_weighted
    assert_in_delta printed.kappa, 0.75, 1.0e-12

    {:ok, config} =
      Judge.init(
        judge: @judge,
        rubric: "Score how completely the answer resolves the question.",
        scale: {:likert, 1, 3},
        threshold: 0.5,
        seed: 11
      )

    assert printed.fingerprint_id == Judge.fingerprint_id(config)

    {:ok, store} = SQLite.init(path: db)
    on_exit(fn -> SQLite.close(store) end)
    assert {:ok, ^printed} = SQLite.get_calibration(store, printed.fingerprint_id)
  end

  test "promote, check and diff work cleanly against an SQLite store", %{tmp_dir: dir} do
    spec = "sqlite:" <> Path.join(dir, "profiles.sqlite3")

    for text <- ["ONE", "TWO"] do
      profile = F.sealed(F.full_components(text), F.agent(), %{"name" => "support"})
      path = Path.join(dir, text <> ".json")
      File.write!(path, Profile.encode(profile))
      assert {0, _} = run_task(Promote, ["--store", spec, "support", "production", path])
    end

    assert {0, summary} =
             run_task(Check, [
               "--agent",
               "NousTest.ProfileFixtures.agent",
               "--store",
               spec,
               "--ref",
               "support@production"
             ])

    assert summary =~ "1 ok, 0 failed"

    assert {0, report} =
             run_task(Diff, [
               "--store",
               spec,
               "--format",
               "markdown",
               "support#1",
               "support@production"
             ])

    assert report =~ "ONE INSTRUCTIONS"
    assert report =~ "TWO INSTRUCTIONS"
  end
end
