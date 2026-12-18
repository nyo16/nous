defmodule Nous.Eval.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: Nous.Eval.Registry},
      {Task.Supervisor, name: Nous.Eval.TaskSupervisor}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Nous.Eval.Supervisor)
  end

  @impl true
  def stop(_state) do
    # The handler uses named tables and survives their owner's restarts.
    :telemetry.detach(Nous.Eval.Trace.Collector.handler_id())
    :ok
  end

  @doc false
  def via(key), do: {:via, Registry, {Nous.Eval.Registry, key}}
end
