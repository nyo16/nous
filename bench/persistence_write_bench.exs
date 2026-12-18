# Concurrent writes to the persistence and workflow checkpoint ETS stores.
#
# Callers insert directly into ETS. Each supervised owner checks the size cap
# asynchronously, so these timings include enqueueing the check, not waiting
# for eviction. Each batch writes div(10_000, C) times per writer (C=1, 8, 64).
#
#   Run: mix run bench/persistence_write_bench.exs   (benchee is a :dev dep)

alias Nous.Persistence.ETS, as: Persistence
alias Nous.Workflow.Checkpoint.ETS, as: Checkpoint

writes = 10_000

# ~2KB payload approximating a serialized context
payload = %{
  "messages" =>
    for i <- 1..10 do
      %{"role" => "user", "content" => "message #{i}: " <> String.duplicate("x", 150)}
    end,
  "deps" => %{"counter" => 42},
  "iteration" => 7
}

persistence_batch = fn concurrency ->
  per_task = div(writes, concurrency)

  1..concurrency
  |> Enum.map(fn worker ->
    Task.async(fn ->
      for i <- 1..per_task do
        :ok = Persistence.save("bench_session_#{worker}", Map.put(payload, "seq", i))
      end
    end)
  end)
  |> Task.await_many(:infinity)
end

checkpoint_batch = fn concurrency ->
  per_task = div(writes, concurrency)

  1..concurrency
  |> Enum.map(fn worker ->
    Task.async(fn ->
      for i <- 1..per_task do
        :ok =
          Checkpoint.save(%{
            run_id: "bench_run_#{worker}",
            workflow_id: "bench_wf",
            data: Map.put(payload, "seq", i)
          })
      end
    end)
  end)
  |> Task.await_many(:infinity)
end

Benchee.run(
  %{
    "persistence 10k writes, C=1" => fn -> persistence_batch.(1) end,
    "persistence 10k writes, C=8" => fn -> persistence_batch.(8) end,
    "persistence 10k writes, C=64" => fn -> persistence_batch.(64) end,
    "checkpoint 10k writes, C=1" => fn -> checkpoint_batch.(1) end,
    "checkpoint 10k writes, C=8" => fn -> checkpoint_batch.(8) end,
    "checkpoint 10k writes, C=64" => fn -> checkpoint_batch.(64) end
  },
  warmup: 1,
  time: 3,
  print: [fast_warning: false]
)
