defmodule Nous.Eval.Supervisor do
  @moduledoc false

  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: Nous.Eval.Registry},
      {Task.Supervisor, name: Nous.Eval.TaskSupervisor}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  # The supervisor registers its own name before starting its children.
  # Only the last child's name guarantees the registry is ready for via/1.
  @spec ensure_started() :: :ok
  def ensure_started do
    if Process.whereis(Nous.Eval.TaskSupervisor),
      do: :ok,
      else: start_child(Nous.Supervisor, __MODULE__)
  end

  def task_supervisor(supervisor \\ Nous.Eval.TaskSupervisor)

  def task_supervisor(Nous.Eval.TaskSupervisor) do
    :ok = ensure_started()
    Nous.Eval.TaskSupervisor
  end

  def task_supervisor(supervisor), do: supervisor

  def via(key), do: {:via, Registry, {Nous.Eval.Registry, key}}

  def ensure_child(child) do
    :ok = ensure_started()
    start_child(__MODULE__, child)
  end

  # Both supervisors serialize concurrent starts, including a retained
  # child spec that another caller is already restarting.
  defp start_child(parent, child) do
    case Supervisor.start_child(parent, child) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, :already_present} -> restart_child(parent, child)
      {:error, reason} -> raise "cannot start #{inspect(child)}: #{inspect(reason)}"
    end
  end

  defp restart_child(parent, child) do
    case Supervisor.restart_child(parent, child) do
      {:ok, _pid} -> :ok
      {:error, :running} -> :ok
      {:error, reason} -> raise "cannot restart #{inspect(child)}: #{inspect(reason)}"
    end
  end
end
