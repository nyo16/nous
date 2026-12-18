defmodule Mix.Nous.EvalFixtures do
  @moduledoc false
  import ExUnit.Assertions

  alias Mix.Tasks.Nous.Eval, as: EvalTask
  alias Nous.Eval.JudgeStub

  defmodule Calibrated do
    @moduledoc false
    use Nous.Eval

    @impl true
    def dataset do
      for id <- ~w(a b c d e) do
        %{id: id, input: "question #{id}", tags: ["t-#{id}"], split: "test"}
      end
    end

    @impl true
    def scorers,
      do: [{Nous.Eval.Scorers.Judge, judge: "openai:gpt-4o-mini", require_calibration: true}]

    @impl true
    def agent(_ctx), do: Nous.new("openai:gpt-4o-mini")
  end

  def install_judge do
    JudgeStub.install(fn %{system: system, user: user} ->
      if system =~ "evaluation judge" do
        case Regex.run(~r/judge says: (\w+)/, JudgeStub.fenced(user, "AGENT_OUTPUT")) do
          [_, label] -> JudgeStub.verdict(label)
          nil -> JudgeStub.verdict("pass")
        end
      else
        "good answer"
      end
    end)
  end

  def write_cases(dir, rows) do
    path = Path.join(dir, "judge_cases.jsonl")

    lines =
      rows
      |> Enum.with_index(1)
      |> Enum.map(fn {{human, judge, split}, i} ->
        JSON.encode!(%{
          "id" => "c#{i}",
          "input" => "question #{i}",
          "output" => "answer #{i}; judge says: #{judge}",
          "human_label" => human,
          "annotator" => "ana",
          "split" => split,
          "group" => "c#{i}",
          "provenance" => "fixture"
        })
      end)

    File.write!(path, Enum.join(lines, "\n") <> "\n")
    path
  end

  def run_task(module, args) do
    code =
      try do
        module.run(args)
        0
      catch
        :exit, {:shutdown, code} -> code
      end

    {code, output()}
  end

  defp output do
    receive do
      {:mix_shell, _kind, [text]} -> text <> "\n" <> output()
    after
      0 -> ""
    end
  end

  def run_id(output) do
    [_, id] = Regex.run(~r/Stored run (\S+) in/, output)
    id
  end

  def task_args(module, store, extra),
    do: ["--task", inspect(module), "--k", "2", "--seed", "1", "--store", store | extra]

  # The same open store must supply judge calibration and persist the run
  # so the baseline set afterwards sees it, including on DuckDB.
  def calibrated_flow(store, dir) do
    install_judge()
    rows = for label <- ~w(pass fail pass fail pass fail), do: {label, label, "holdout"}
    dataset = write_cases(dir, rows)

    assert {0, out} =
             run_task(EvalTask.Judge.Calibrate, [
               "--judge",
               "openai:gpt-4o-mini",
               "--dataset",
               dataset,
               "--store",
               store
             ])

    assert out =~ "Stored in #{store} under "

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {code, out} = run_task(EvalTask, task_args(Calibrated, store, ["--set-baseline", "main"]))

        assert code == 0, out
        source = run_id(out)
        assert out =~ "Baseline main -> #{source}"

        {code, out} = run_task(EvalTask.Rescore, [source, "--store", store])

        assert code == 0, out
        assert out =~ "Re-scored #{source} as "
      end)

    refute log =~ "requires a calibration"
    refute log =~ "without a calibration"
  end
end
