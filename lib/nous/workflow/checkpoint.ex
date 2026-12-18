defmodule Nous.Workflow.Checkpoint do
  @moduledoc """
  Checkpoint for suspending and resuming workflow execution.

  When a workflow is paused (via hook, atomics signal, or human checkpoint),
  a checkpoint captures the full execution state so the workflow can be
  resumed later.

  ## Fields

  | Field | Description |
  |-------|-------------|
  | `workflow_id` | Graph ID |
  | `run_id` | Unique run identifier |
  | `node_id` | Node where execution paused |
  | `state` | Full workflow state at pause point |
  | `status` | `:suspended` or `:completed` or `:failed` |
  | `reason` | Why the workflow was paused |
  | `created_at` | When checkpoint was created |
  """

  alias __MODULE__

  @type t :: %Checkpoint{
          workflow_id: String.t(),
          run_id: String.t(),
          node_id: String.t() | nil,
          state: Nous.Workflow.State.t(),
          status: :suspended | :completed | :failed,
          reason: term(),
          created_at: DateTime.t()
        }

  defstruct [
    :workflow_id,
    :run_id,
    :node_id,
    :state,
    :reason,
    status: :suspended,
    created_at: nil
  ]

  @doc """
  Create a new checkpoint from execution context.
  """
  @spec new(map()) :: t()
  def new(attrs) when is_map(attrs) do
    %Checkpoint{
      workflow_id: Map.fetch!(attrs, :workflow_id),
      run_id: Map.get(attrs, :run_id) || generate_id(),
      node_id: Map.get(attrs, :node_id),
      state: Map.fetch!(attrs, :state),
      status: Map.get(attrs, :status, :suspended),
      reason: Map.get(attrs, :reason),
      created_at: DateTime.utc_now()
    }
  end

  defp generate_id do
    :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
  end
end

defmodule Nous.Workflow.Checkpoint.Store do
  @moduledoc """
  Behaviour for checkpoint storage backends.
  """

  alias Nous.Workflow.Checkpoint

  @callback save(Checkpoint.t()) :: :ok | {:error, term()}
  @callback load(run_id :: String.t()) :: {:ok, Checkpoint.t()} | {:error, :not_found}
  @callback list(workflow_id :: String.t()) :: {:ok, [Checkpoint.t()]}
  @callback delete(run_id :: String.t()) :: :ok | {:error, term()}
end

defmodule Nous.Workflow.Checkpoint.ETS do
  @moduledoc """
  ETS-backed checkpoint store. Suitable for development and testing.

  The first operation starts a supervised owner. Reads and writes go directly
  to ETS; the owner periodically expires old writes and trims the oldest
  writes asynchronously when the cap is exceeded. Saving a checkpoint again
  refreshes its lifetime; reading it does not.

  Configure before first use (defaults shown, times in milliseconds):

      config :nous, :workflow_checkpoint_ets,
        ttl: :timer.hours(24),
        max_entries: 10_000,
        sweep_interval: :timer.minutes(5)

  Set `ttl` or `max_entries` to `:infinity` to disable that bound. Expired
  checkpoints remain visible until the next sweep.

  Note: Data is lost on node restart. For production, use a persistent
  backend.
  """

  @behaviour Nous.Workflow.Checkpoint.Store

  @table :nous_workflow_checkpoints

  defmodule TableOwner do
    @moduledoc false
    def start_link(_opts) do
      Nous.Persistence.ETS.TableOwner.start_link(
        __MODULE__,
        :nous_workflow_checkpoints,
        :workflow_checkpoint_ets
      )
    end
  end

  @doc false
  def child_spec(_opts) do
    %{id: __MODULE__, start: {TableOwner, :start_link, [[]]}, type: :worker}
  end

  @doc false
  @spec ensure_started() :: :ok
  def ensure_started, do: Nous.Persistence.ETS.TableOwner.ensure_started(@table, __MODULE__)

  @impl true
  def save(%{run_id: run_id} = checkpoint) when is_binary(run_id) do
    ensure_started()
    true = :ets.insert(@table, {run_id, checkpoint, System.monotonic_time()})
    GenServer.cast(TableOwner, :enforce_max_entries)
    :ok
  end

  @impl true
  def load(run_id) do
    ensure_started()

    case :ets.lookup(@table, run_id) do
      [{^run_id, checkpoint, _saved_at}] -> {:ok, checkpoint}
      [] -> {:error, :not_found}
    end
  end

  # `is_binary` guard: an atom argument like `:_` or `:"$1"` interpolated into
  # the matchspec pattern would act as an ETS wildcard/match variable and list
  # every workflow's checkpoints instead of none.
  @impl true
  def list(workflow_id) when is_binary(workflow_id) do
    ensure_started()

    # Filter in ETS so unrelated checkpoint state never enters the caller's heap.
    checkpoints =
      @table
      |> :ets.select([
        {{:_, :"$1", :_}, [{:==, {:map_get, :workflow_id, :"$1"}, workflow_id}], [:"$1"]}
      ])
      |> Enum.sort_by(& &1.created_at, {:desc, DateTime})

    {:ok, checkpoints}
  end

  @impl true
  def delete(run_id) do
    ensure_started()
    :ets.delete(@table, run_id)
    :ok
  end
end
