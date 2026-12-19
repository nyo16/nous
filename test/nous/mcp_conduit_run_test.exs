defmodule Nous.MCPConduitRunTest do
  use ExUnit.Case, async: false

  alias ConduitMcp.Client
  alias ConduitMcp.Client.Transport
  alias Nous.{MCP, Message, RunContext, ToolExecutor, Usage}
  alias Nous.Test.ConduitServer

  @moduletag :capture_log
  @grants %{"docs" => ["search"]}
  @args %{"query" => "OTP"}
  @alice %{tenant_id: "acme", user_id: "alice"}

  @behaviour MCP.Connection
  @impl true
  def connect(ctx), do: {:ok, {MCP.Adapters.Conduit, ctx.deps.client}}

  defmodule Model do
    def request(_, messages, settings) do
      [%{"function" => %{"name" => "docs__search", "parameters" => %{"required" => ["query"]}}}] =
        settings.tools

      case List.last(messages) do
        %Message{role: :user} ->
          call = %{id: "one", name: "docs__search", arguments: %{"query" => "OTP"}}
          {:ok, Message.assistant("", tool_calls: [call], metadata: %{usage: %Usage{}})}

        %Message{role: :tool} = message ->
          {:ok, Message.assistant(Message.extract_text(message), metadata: %{usage: %Usage{}})}
      end
    end

    def count_tokens(_), do: 0
  end

  setup do
    before = Application.fetch_env(:nous, :mcp)
    Application.put_env(:nous, :mcp, docs: __MODULE__)
    Nous.ModelDispatcher.put_dispatcher(Model)

    on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:nous, :mcp, value)
        :error -> Application.delete_env(:nous, :mcp)
      end
    end)
  end

  test "a real HTTP tool reaches the model without protocol metadata" do
    server =
      start_supervised!(
        {Bandit,
         plug:
           {ConduitMcp.Transport.StreamableHTTP,
            server_module: ConduitServer, allowed_origins: ["http://localhost"]},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    check_run({Transport.StreamableHTTP, url: "http://127.0.0.1:#{port}/"})
  end

  test "the same agent can use a stdio server" do
    # Use the VM that built the fixture, even when PATH starts with a version manager.
    elixir = Path.expand("../../bin/elixir", to_string(:code.lib_dir(:elixir)))
    erl_bin = Path.join(to_string(:code.root_dir()), "bin")

    check_run(
      {Transport.Stdio,
       command: if(File.regular?(elixir), do: elixir, else: System.find_executable("elixir")),
       args: ["--erl", "+S 2:2", "-e", "Nous.Test.ConduitServer.stdio()"],
       env: %{
         "ERL_LIBS" => Path.join(Mix.Project.build_path(), "lib"),
         "PATH" => erl_bin <> ":" <> System.fetch_env!("PATH")
       }}
    )
  end

  defp check_run(transport) do
    client = start_client(transport: transport)
    agent = Nous.new("openai:test", mcp: [docs: [:search]])
    assert {:ok, result} = Nous.run(agent, "Search for OTP", deps: %{client: client})
    assert result.usage.tool_calls == 1
    assert result.output =~ "MCP_RESULT>>>"
    assert result.output =~ "found: OTP"
    assert result.output =~ "supervisors"
    assert result.output =~ "public-field"
    refute result.output =~ "private-"
  end

  test "listing and remembered approvals use only the current tenant and user" do
    owner = self()

    visible = fn _, ctx ->
      send(owner, {:listed, ctx.principal})
      true
    end

    approve = fn _, ctx ->
      send(owner, {:asked, ctx.principal})
      {:allow, :always}
    end

    client = start_client(policy: [ask: ["search"]], on_ask: approve, tools: [include: [visible]])
    alice = context(client, Map.put(@alice, :token, "not-for-conduit"))
    assert {:ok, [tool]} = MCP.tools(@grants, alice)
    assert_received {:listed, @alice}
    refute_received {:listed, %{token: _}}

    for principal <- [@alice, %{@alice | user_id: "bob"}, %{@alice | tenant_id: "other"}] do
      ctx = context(client, Map.put(principal, :token, "secret"))
      assert {:ok, _} = ToolExecutor.execute(tool, @args, ctx)
      assert_received {:asked, ^principal}
      assert {:ok, _} = ToolExecutor.execute(tool, @args, context(client, principal))
      refute_received {:asked, _}
    end

    invalid = context(client, %{user_id: "alice"})
    assert {:error, {:mcp, "docs", :unauthenticated}} = MCP.tools(@grants, invalid)
    assert {:error, {:mcp, "docs", :unauthenticated}} = ToolExecutor.execute(tool, @args, invalid)
    refute_received {:asked, _}
  end

  test "a failed post-hook cannot present a completed action as a remote failure" do
    fail = fn _, _, _ -> raise "withhold" end

    client =
      start_client(
        policy: [allow: ["docs/search"]],
        hooks: [post_tool_call: [{:all, fail, on_error: :fail}]]
      )

    agent = Nous.new("openai:test", mcp: @grants)

    assert {:error, {:mcp, "docs", :unknown_outcome}} =
             Nous.run(agent, "Search", deps: %{client: client})
  end

  defp context(client, principal),
    do: RunContext.new(%{client: client}, mcp_grants: @grants, principal: principal)

  defp start_client(opts) do
    name = {__MODULE__, make_ref()}
    opts = Keyword.put_new(opts, :transport, {Transport.InProcess, server: ConduitServer})
    start_supervised!({Client, [name: name, server_id: "docs"] ++ opts})
    assert :ok = Client.await_ready(name, 10_000)
    name
  end
end
