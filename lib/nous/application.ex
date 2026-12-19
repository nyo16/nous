defmodule Nous.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Canonicalise the sandbox temp roots once here so Nous.Sandbox.confine/2
    # never has to touch the filesystem (see Nous.Sandbox.warm/0).
    Nous.Sandbox.warm()

    # Only the HTTP pool, task supervisor and agent infrastructure are
    # unconditional. Optional runtimes bring their own registries; ETS stores
    # and the Eval supervision tree start on first use.
    children =
      [
        {Finch, name: Nous.Finch, pools: finch_pools()},
        {Task.Supervisor, name: Nous.TaskSupervisor},
        Nous.AgentRegistry,
        Nous.AgentDynamicSupervisor
      ] ++
        optional_decision_model_children() ++
        optional_code_runtime_children() ++
        optional_monitoring_children() ++
        optional_event_sink_children()

    # Tuned restart limits to match AgentDynamicSupervisor - default 3-in-5
    # would cascade to take Nous.AgentRegistry + the dynamic supervisor down
    # together if a Finch / Task.Supervisor restart trips the limit.
    opts = [
      strategy: :one_for_one,
      name: Nous.Supervisor,
      max_restarts: 100,
      max_seconds: 10
    ]

    Supervisor.start_link(children, opts)
  end

  @impl true
  def stop(_state) do
    # The handler targets named tables and survives their owner's restarts.
    :telemetry.detach(Nous.Eval.Trace.Collector.handler_id())
    :ok
  end

  defp optional_event_sink_children do
    if Application.get_env(:nous, :event_sinks, []) == [], do: [], else: [Nous.EventSinks]
  end

  defp optional_monitoring_children do
    if Application.get_env(:nous, :monitoring, [])[:enabled] == true,
      do: [Nous.Monitoring],
      else: []
  end

  if Code.ensure_loaded?(LlamaCppEx.Decision) do
    defp optional_decision_model_children do
      [{Registry, keys: :unique, name: Nous.DecisionModel.Registry}]
    end
  else
    defp optional_decision_model_children, do: []
  end

  # tyrex is an optional dep behind `Nous.CodeRuntime.JS`. Two children, both
  # only meaningful when a code run can actually happen:
  #
  # - the Registry maps a tyrex runtime pid to the session that owns it. The
  #   bridge runs inside the runtime's process, so `self()` there is the one
  #   piece of identity guest JavaScript cannot forge - which is exactly why the
  #   lookup is keyed by it rather than by anything travelling in the payload.
  # - the DynamicSupervisor owns one temporary Session per run. `:temporary`
  #   because a code run is not restartable: re-running a model-authored program
  #   would repeat whatever side effects its tools already committed.
  if Code.ensure_loaded?(Tyrex) do
    defp optional_code_runtime_children do
      [
        {Registry, keys: :unique, name: Nous.CodeRuntime.JS.Registry},
        {DynamicSupervisor, strategy: :one_for_one, name: Nous.CodeRuntime.JS.Supervisor}
      ]
    end
  else
    defp optional_code_runtime_children, do: []
  end

  # Finch pool sizing (P-2). This was `size: 10, count: 1`, which capped the
  # whole node at 10 in-flight requests per provider host — below Finch's own
  # default of 50 — and funnelled every checkout through a single pool process,
  # which is precisely the contention `parallel_tool_calls` exists to avoid.
  #
  # - `size: 50` is Finch's stock default: 50 connections per pool per
  #   destination. Five times the old ceiling, and a number Finch itself
  #   considers safe as a default.
  # - `count: min(schedulers_online(), 4)` shards checkouts across up to four
  #   pool processes so the pool manager is no longer a single serialization
  #   point. Capped at 4 rather than one-per-scheduler because a checkout is
  #   pinned to the shard it picked: more shards fragment the connection pool
  #   (a request waits on its own shard while another shard sits idle), and on
  #   a 64-core box one-per-scheduler would imply a 3200-connection ceiling per
  #   provider host, which no provider wants.
  #
  # Connections are opened lazily, so `size * count` is a ceiling, not an
  # allocation. Finch keys pools by destination, so every provider host gets
  # its own pool instance from this one spec — the numbers are shared, the
  # connections are not. Per-host tuning goes in the same map:
  #
  #     config :nous, :finch_pools, %{
  #       "https://api.openai.com" => [size: 200, count: 8],
  #       default: [size: 50, count: 4]
  #     }
  # Public (but @doc false) so the config contract is testable without
  # restarting the application supervisor.
  @doc false
  def finch_pools do
    Application.get_env(:nous, :finch_pools, %{
      default: [size: 50, count: min(System.schedulers_online(), 4)]
    })
  end
end
