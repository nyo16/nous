defmodule Mix.Tasks.Nous.Eval.Datasets.FetchTest do
  # Mix.shell is global.
  use ExUnit.Case, async: false

  alias Mix.Tasks.Nous.Eval.Datasets.Fetch, as: FetchTask
  alias Nous.Eval.Guard.{Dataset, Registry}

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  defp drain_info do
    Stream.repeatedly(fn ->
      receive do: ({:mix_shell, :info, [line]} -> line), after: (0 -> nil)
    end)
    |> Enum.take_while(& &1)
  end

  defp seed_builtin_cache(tmp_dir) do
    fixtures_dir = Path.expand("../../../fixtures/guard", __DIR__)
    cache_dir = Path.join(tmp_dir, "cache")
    downloads_dir = Path.join([cache_dir, "eval", "downloads"])
    File.mkdir_p!(downloads_dir)

    previous = Application.fetch_env(:nous, :eval_cache_dir)
    Application.put_env(:nous, :eval_cache_dir, cache_dir)

    on_exit(fn ->
      case previous do
        {:ok, val} -> Application.put_env(:nous, :eval_cache_dir, val)
        :error -> Application.delete_env(:nous, :eval_cache_dir)
      end
    end)

    for {name, sha} <- Registry.builtin_files() do
      File.cp!(Path.join(fixtures_dir, name), Path.join(downloads_dir, sha))
    end

    cache_dir
  end

  test "--list prints the registry with each source's licence status" do
    FetchTask.run(["--list"])
    lines = drain_info()

    assert Enum.any?(lines, &(&1 =~ ~r/^deepset\/prompt-injections\s+allowed\s+Apache-2.0/))
    assert Enum.any?(lines, &(&1 =~ ~r/^lmsys\/toxic-chat\s+denied\s+CC-BY-NC-4.0/))
    assert Enum.any?(lines, &(&1 =~ ~r/^ai-safety-institute\/AgentHarm\s+terms/))
  end

  test "a denied source exits 2 without downloading" do
    assert catch_exit(FetchTask.run(["lmsys/toxic-chat"])) == {:shutdown, 2}

    assert_received {:mix_shell, :error, [message]}
    assert message =~ "not fetched: CC-BY-NC-4.0"
  end

  test "bad arguments exit 2" do
    assert catch_exit(FetchTask.run(["--bogus"])) == {:shutdown, 2}
    assert_received {:mix_shell, :error, [message]}
    assert message =~ "invalid option --bogus"
  end

  test "missing or extra positional arguments exit 2" do
    assert catch_exit(FetchTask.run([])) == {:shutdown, 2}
    assert_received {:mix_shell, :error, [missing_msg]}
    assert missing_msg =~ "expected a SOURCE"

    assert catch_exit(FetchTask.run(["nous_builtin", "extra"])) == {:shutdown, 2}
    assert_received {:mix_shell, :error, [extra_msg]}
    assert extra_msg =~ "unexpected argument"
  end

  @tag :tmp_dir
  test "--accept-terms and --hf-token-env options are parsed and wired through", %{
    tmp_dir: tmp_dir
  } do
    # Without --accept-terms, the terms gate stops before any network call.
    assert catch_exit(FetchTask.run(["ai-safety-institute/AgentHarm"])) == {:shutdown, 2}
    assert_received {:mix_shell, :error, [terms_msg]}
    assert terms_msg =~ "--accept-terms ai-safety-institute/AgentHarm"

    # Passing a non-matching --accept-terms value still rejects cleanly offline.
    assert catch_exit(
             FetchTask.run([
               "ai-safety-institute/AgentHarm",
               "--accept-terms",
               "other/source",
               "--hf-token-env",
               "NOUS_TEST_HF_TOKEN"
             ])
           ) == {:shutdown, 2}

    assert_received {:mix_shell, :error, [mismatch_msg]}
    assert mismatch_msg =~ "--accept-terms ai-safety-institute/AgentHarm"

    # --hf-token-env is accepted on the cached nous_builtin fetch path without hitting the network.
    seed_builtin_cache(tmp_dir)
    out = Path.join(tmp_dir, "builtin_out")

    assert :ok =
             FetchTask.run([
               "nous_builtin",
               "--out",
               out,
               "--hf-token-env",
               "NOUS_TEST_HF_TOKEN"
             ])

    assert_received {:mix_shell, :info, [info_msg]}
    assert info_msg =~ "nous_builtin:"
  end

  @tag :tmp_dir
  test "fetches nous_builtin with --out, --sample, and --seed", %{tmp_dir: tmp_dir} do
    seed_builtin_cache(tmp_dir)

    out_a = Path.join(tmp_dir, "out_a")
    out_a_repeat = Path.join(tmp_dir, "out_a_repeat")
    out_b = Path.join(tmp_dir, "out_b")

    assert :ok ==
             FetchTask.run(["nous_builtin", "--out", out_a, "--sample", "20", "--seed", "seed-a"])

    info_a = drain_info()

    assert {:ok, ds_a} = Dataset.load(out_a)
    assert length(ds_a.cases) > 0
    assert length(ds_a.cases) < 50
    assert ds_a.manifest["split_seed"] == "seed-a"
    assert File.exists?(Path.join(out_a, "NOTICE"))

    assert Enum.any?(
             info_a,
             &(&1 =~ "nous_builtin: #{length(ds_a.cases)} cases written to #{out_a}")
           )

    # Re-running with identical --sample and --seed is deterministic.
    assert :ok ==
             FetchTask.run([
               "nous_builtin",
               "--out",
               out_a_repeat,
               "--sample",
               "20",
               "--seed",
               "seed-a"
             ])

    _ = drain_info()
    assert {:ok, ds_a_repeat} = Dataset.load(out_a_repeat)
    assert Enum.map(ds_a_repeat.cases, & &1.id) == Enum.map(ds_a.cases, & &1.id)

    # A different --seed selects a different sample and records the new split_seed.
    assert :ok ==
             FetchTask.run(["nous_builtin", "--out", out_b, "--sample", "20", "--seed", "seed-b"])

    _ = drain_info()
    assert {:ok, ds_b} = Dataset.load(out_b)
    assert ds_b.manifest["split_seed"] == "seed-b"
    refute Enum.map(ds_b.cases, & &1.id) == Enum.map(ds_a.cases, & &1.id)
  end
end
