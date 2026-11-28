defmodule Nous.MCP.Runtime do
  @moduledoc false

  alias Nous.Agent.Context

  # A Code Mode program can catch a failed binding and return success. Parallel
  # tools also run in different processes. Keep the first host-actionable error
  # outside both paths, so neither can turn an auth interrupt into model text.
  defstruct [:tools, :interrupt]

  def with_catalog(_agent, %{mcp_grants: grants} = ctx, run) when map_size(grants) == 0,
    do: run.(ctx)

  def with_catalog(_agent, %{needs_response: false} = ctx, run), do: run.(ctx)

  def with_catalog(agent, ctx, run) do
    run_ctx = Context.to_run_context(ctx, permissions: agent.permissions, sandbox: agent.sandbox)

    with {:ok, tools} <- Nous.MCP.tools(ctx.mcp_grants, run_ctx) do
      table = :ets.new(__MODULE__, [:set, :public])
      runtime = %__MODULE__{tools: tools, interrupt: table}

      try do
        case run.(%{ctx | mcp_runtime: runtime}) do
          {:ok, %Context{} = completed} -> {:ok, %{completed | mcp_runtime: nil}}
          other -> other
        end
      after
        :ets.delete(table)
      end
    end
  end

  def tools(nil), do: []
  def tools(%__MODULE__{tools: tools}), do: tools

  def status(nil), do: :ok

  def status(%__MODULE__{interrupt: table}) do
    case :ets.lookup(table, :error) do
      [] -> :ok
      [{:error, reason}] -> {:error, reason}
    end
  end

  def record(
        %Nous.Tool{module: Nous.MCP, name: name},
        {:error, %Nous.Errors.ToolTimeout{}},
        runtime
      ) do
    [server, _remote] = String.split(name, "__", parts: 2)
    interrupt(runtime, {:mcp, server, :unknown_outcome})
  end

  def record(%Nous.Tool{module: Nous.MCP}, {:error, {:mcp, _, reason} = error}, runtime)
      when reason in [
             :unauthenticated,
             :authorization_required,
             :forbidden,
             :unknown_outcome,
             :unavailable
           ],
      do: interrupt(runtime, error)

  def record(_tool, result, _runtime), do: result

  @doc false
  def interrupt(nil, error), do: {:error, error}

  def interrupt(%__MODULE__{interrupt: table} = runtime, error) do
    :ets.insert_new(table, {:error, error})
    status(runtime)
  end
end
