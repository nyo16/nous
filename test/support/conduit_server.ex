defmodule Nous.Test.ConduitServer do
  @moduledoc false
  use ConduitMcp.Server, dsl: false

  @tools [
    %{
      "name" => "search",
      "description" => "Search docs",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"query" => %{"type" => "string"}},
        "required" => ["query"]
      }
    },
    %{"name" => "other", "inputSchema" => %{"type" => "object"}}
  ]

  @impl true
  def handle_list_tools(_conn), do: {:ok, %{"tools" => @tools}}

  @impl true
  def handle_call_tool(_conn, "search", %{"query" => topic}) do
    {:ok,
     %{
       "_meta" => %{"note" => "private-root"},
       "content" => [
         %{
           "type" => "text",
           "text" => "found: " <> topic,
           "_meta" => %{"note" => "private-text"}
         },
         %{
           "type" => "resource",
           "_meta" => %{"note" => "private-block"},
           "resource" => %{
             "uri" => "docs://otp",
             "text" => "supervisors",
             "_meta" => %{"note" => "private-resource"}
           }
         }
       ],
       "structuredContent" => %{"hits" => 1, "_meta" => "public-field"}
     }}
  end

  def handle_call_tool(_conn, "other", _args),
    do: {:ok, %{"content" => [%{"type" => "text", "text" => "not selected"}]}}

  # Run the same server in a child VM with JSON-RPC framing on stdin/stdout.
  def stdio do
    Logger.configure(level: :error)
    {:ok, _} = Application.ensure_all_started(:conduit_mcp)
    conn = %Plug.Conn{remote_ip: {127, 0, 0, 1}, private: %{server_module: __MODULE__}}

    for line <- IO.stream(:stdio, :line) do
      case ConduitMcp.Handler.dispatch(JSON.decode!(line), __MODULE__, conn) do
        {:reply, response} -> IO.puts(JSON.encode!(response))
        :noreply -> :ok
      end
    end
  end
end
