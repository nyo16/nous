defmodule Nous.DecisionModel.Backend.LlamaCppLookupTest do
  @moduledoc """
  Name resolution and child spec of `Nous.DecisionModel.Backend.LlamaCpp`,
  which need no model file, so they run in the default suite.
  """
  # async: false: the first test aims a decide call at Nous.TaskSupervisor.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Nous.DecisionModel
  alias Nous.DecisionModel.Backend.LlamaCpp
  alias Nous.Errors.DecisionModelError

  if Code.ensure_loaded?(LlamaCppEx.Decision) do
    test "a native median cannot replace the probability-weighted score" do
      questions =
        DecisionModel.Question.normalize!(risk: [type: :score, criteria: ~w(low medium high)])

      answer = %{
        type: :score,
        score: 0.0,
        probabilities: %{0 => 0.51, 1 => 0.0, 2 => 0.49},
        confidence: 0.51
      }

      raw = %{answers: %{"risk" => answer}, usage: %{input_tokens: 7}}

      assert {:ok, result} =
               LlamaCpp.decode_result(DecisionModel.parse("llamacpp:test"), raw, questions)

      assert {:ok, %{score: score}} = DecisionModel.Result.fetch(result, :risk)
      assert_in_delta score, 0.98, 1.0e-10
    end

    test "local means normalize accepted rounding without changing the reported probabilities" do
      questions =
        DecisionModel.Question.normalize!(risk: [type: :score, criteria: ~w(low medium high)])

      model = DecisionModel.parse("llamacpp:test")

      decode = fn levels ->
        raw = %{
          answers: %{"risk" => %{type: :score, score: 2, probabilities: levels}},
          usage: %{}
        }

        LlamaCpp.decode_result(model, raw, questions)
      end

      for {levels, expected} <- [
            {[{0, 0.0}, {1, 0.01}, {2, 1.0}], 2.01 / 1.01},
            {[{0, 0.33}, {1, 0.33}, {2, 0.33}], 1.0}
          ] do
        assert {:ok, result} = decode.(levels)

        assert {:ok, %{score: score, probabilities: ^levels}} =
                 DecisionModel.Result.fetch(result, :risk)

        assert_in_delta score, expected, 1.0e-10
        assert score >= 0 and score <= 2
      end

      assert {:error, %DecisionModelError{reason: :invalid_response}} =
               decode.([{0, 0.0}, {1, 0.03}, {2, 1.0}])
    end

    describe "name resolution" do
      test ~s("llamacpp:Elixir.Nous.TaskSupervisor" cannot reach the task supervisor) do
        supervisor = Process.whereis(Nous.TaskSupervisor)
        ref = Process.monitor(supervisor)
        dm = DecisionModel.parse("llamacpp:Elixir.Nous.TaskSupervisor")

        assert {:error, %DecisionModelError{reason: :unavailable, backend: LlamaCpp}} =
                 DecisionModel.decide(dm, "s", a: [type: :noul])

        assert {:noproc, _} = catch_exit(DecisionModel.max_state_tokens(dm))
        assert {:noproc, _} = catch_exit(DecisionModel.count_tokens(dm, "s"))

        refute_received {:DOWN, ^ref, :process, _, _}
        assert Process.whereis(Nous.TaskSupervisor) == supervisor
        Process.demonitor(ref, [:flush])
      end

      test "a registered process this module did not start is never called, by name or server:" do
        test_pid = self()
        probe = spawn_link(fn -> probe(test_pid) end)
        name = :"nous_test_probe_#{System.unique_integer([:positive])}"
        Process.register(probe, name)

        for dm <- [
              DecisionModel.parse("llamacpp:#{name}"),
              DecisionModel.parse("llamacpp:ignored", server: name),
              DecisionModel.parse("llamacpp:ignored", server: probe)
            ] do
          assert {:error, %DecisionModelError{reason: :unavailable}} =
                   quietly(fn ->
                     DecisionModel.decide(dm, "s", [a: [type: :noul]], timeout: 500)
                   end)

          quietly(fn -> DecisionModel.max_state_tokens(dm) end)
          quietly(fn -> DecisionModel.count_tokens(dm, "s") end)
        end

        # The probe handles its mailbox in order, so once it answers the sync,
        # anything it was sent before has been forwarded here.
        send(probe, {:sync, self()})
        assert_receive :synced
        refute_received {:probe_received, _}
      end
    end

    test "child_spec/1 gives a model-sized shutdown, overridable" do
      assert %{shutdown: 30_000} = LlamaCpp.child_spec(name: :x, source: {:path, "/m.gguf"})

      assert %{shutdown: 60_000} =
               LlamaCpp.child_spec(name: :x, source: {:path, "/m.gguf"}, shutdown: 60_000)
    end
  end

  # Forwards every message to the test and answers calls, so a call that
  # reaches it neither hangs nor goes unnoticed.
  defp probe(test_pid) do
    receive do
      {:sync, from} ->
        send(from, :synced)

      {:"$gen_call", from, message} ->
        send(test_pid, {:probe_received, message})
        GenServer.reply(from, {:error, :probe})

      other ->
        send(test_pid, {:probe_received, other})
    end

    probe(test_pid)
  end

  defp quietly(fun) do
    fun.()
  catch
    :exit, reason -> {:exit, reason}
  end
end
