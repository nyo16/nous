defmodule Nous.Workflow.CheckpointETSTest do
  use ExUnit.Case, async: false

  alias Nous.Workflow.{Checkpoint, State}
  alias Nous.Workflow.Checkpoint.ETS

  setup do
    previous = Application.fetch_env(:nous, :workflow_checkpoint_ets)
    remove_owner()

    on_exit(fn ->
      remove_owner()

      case previous do
        {:ok, opts} -> Application.put_env(:nous, :workflow_checkpoint_ets, opts)
        :error -> Application.delete_env(:nous, :workflow_checkpoint_ets)
      end
    end)
  end

  defp remove_owner do
    case Supervisor.terminate_child(Nous.Supervisor, ETS) do
      :ok -> :ok = Supervisor.delete_child(Nous.Supervisor, ETS)
      {:error, :not_found} -> :ok
    end
  end

  defp checkpoint(id) do
    Checkpoint.new(%{workflow_id: "workflow", run_id: id, state: State.new(%{id: id})})
  end

  test "concurrent first use and restart retain checkpoints when the writers exit" do
    for pass <- 1..2 do
      if pass == 2, do: :ok = Supervisor.terminate_child(Nous.Supervisor, ETS)
      checkpoints = Enum.map(1..16, &checkpoint("run-#{&1}"))

      checkpoints
      |> Task.async_stream(&ETS.save/1, max_concurrency: 16)
      |> Enum.each(fn result -> assert result == {:ok, :ok} end)

      assert {:ok, saved} = ETS.list("workflow")
      assert Enum.sort(saved) == Enum.sort(checkpoints)
    end
  end

  test "a busy owner does not block checkpoint writes, reads or deletion" do
    :ok = ETS.ensure_started()
    :ok = :sys.suspend(ETS.TableOwner)

    try do
      task =
        Task.async(fn ->
          cp = checkpoint("direct")
          :ok = ETS.save(cp)
          {:ok, ^cp} = ETS.load(cp.run_id)
          :ok = ETS.delete(cp.run_id)
          ETS.load(cp.run_id)
        end)

      assert {:error, :not_found} = Task.await(task, 1_000)
    after
      :ok = :sys.resume(ETS.TableOwner)
    end
  end

  test "the cap evicts the oldest write even with TTL disabled" do
    Application.put_env(:nous, :workflow_checkpoint_ets, ttl: :infinity, max_entries: 2)
    for id <- ["a", "b", "c"], do: :ok = ETS.save(checkpoint(id))
    :ok = GenServer.call(ETS.TableOwner, :sync)

    assert {:error, :not_found} = ETS.load("a")
    assert {:ok, %{run_id: "b"}} = ETS.load("b")
    assert {:ok, %{run_id: "c"}} = ETS.load("c")
  end

  test "a sweep expires writes even with the cap disabled" do
    Application.put_env(:nous, :workflow_checkpoint_ets,
      ttl: 0,
      max_entries: :infinity,
      sweep_interval: :timer.hours(1)
    )

    cp = checkpoint("expired")
    :ok = ETS.save(cp)
    assert {:ok, ^cp} = ETS.load(cp.run_id)
    send(ETS.TableOwner, :sweep)
    :ok = GenServer.call(ETS.TableOwner, :sync)
    assert {:error, :not_found} = ETS.load(cp.run_id)
    assert {:ok, []} = ETS.list("workflow")
  end
end
