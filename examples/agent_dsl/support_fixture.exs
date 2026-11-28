defmodule NousExamples.Support do
  @moduledoc """
  Two in-process MCP connections for the support example. The demo principal
  stands in for the authenticated request. The host owns both the connections
  and the preference store.
  """
  alias Nous.Memory.{Entry, Store.ETS}

  defmodule Helpdesk do
    @behaviour Nous.MCP.Connection

    @impl true
    def connect(%Nous.RunContext{principal: %{tenant_id: "acme", user_id: "sam"}}),
      do: {:ok, {NousExamples.Support.Adapter, :helpdesk}}

    def connect(_), do: {:error, :forbidden}
  end

  defmodule Docs do
    @behaviour Nous.MCP.Connection
    @impl true
    def connect(_ctx), do: {:ok, {NousExamples.Support.Adapter, :docs}}
  end

  defmodule Adapter do
    @behaviour Nous.MCP.Adapter

    @impl true
    def list_tools(:helpdesk, nil), do: {:ok, [descriptor("get_ticket", "id")], nil}

    def list_tools(:docs, nil),
      do: {:ok, [descriptor("search", "query"), descriptor("fetch", "page")], nil}

    @impl true
    def call_tool(:helpdesk, "get_ticket", %{"id" => "1842"}),
      do: {:ok, "How do I reset my password?"}

    def call_tool(:docs, "search", %{"query" => _}), do: {:ok, "password-reset"}

    def call_tool(:docs, "fetch", %{"page" => "password-reset"}),
      do: {:ok, "Use Forgot password on the sign-in page."}

    def call_tool(_, _, _), do: {:error, :remote_error}

    defp descriptor(name, arg) do
      %{
        "name" => name,
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{arg => %{"type" => "string"}},
          "required" => [arg]
        }
      }
    end
  end

  def read_only_memory,
    do: %Nous.Permissions.Policy{deny_names: MapSet.new(["remember", "forget"])}

  def load!(path) do
    Nous.load_agent!(path,
      plugins: %{"memory" => Nous.Plugins.Memory},
      mcp: %{"helpdesk" => ["get_ticket"], "docs" => ["search", "fetch"]},
      permissions: read_only_memory()
    )
  end

  def run(agent) do
    principal = %{tenant_id: "acme", user_id: "sam"}
    {:ok, store} = ETS.init([])

    preference =
      Entry.new(%{
        agent_id: agent.name,
        namespace: principal.tenant_id,
        user_id: principal.user_id,
        content: "Preferred language: Spanish"
      })

    {:ok, ^store} = ETS.store(store, preference)
    run(agent, principal, store)
  end

  def run(agent, principal, store) do
    previous = Application.fetch_env(:nous, :mcp)
    Application.put_env(:nous, :mcp, helpdesk: Helpdesk, docs: Docs)

    try do
      NousExamples.Offline.run(agent, "Draft a reply to ticket 1842.",
        principal: principal,
        deps: %{
          memory_config: %{
            store: ETS,
            store_state: store,
            scoped: true,
            auto_inject: false,
            auto_update_memory: false
          }
        }
      )
    after
      case previous do
        {:ok, value} -> Application.put_env(:nous, :mcp, value)
        :error -> Application.delete_env(:nous, :mcp)
      end
    end
  end
end
