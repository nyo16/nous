defmodule Nous.RunContextTest do
  use ExUnit.Case, async: true

  alias Nous.{Hook, Permissions, RunContext, Sandbox, Usage}

  doctest RunContext

  describe "new/2" do
    test "sets defaults for all 12 fields" do
      deps = %{database: :my_db, api_key: "secret"}

      ctx = RunContext.new(deps)

      assert MapSet.new(Map.keys(Map.from_struct(ctx))) ==
               MapSet.new([
                 :deps,
                 :principal,
                 :mcp_grants,
                 :mcp_runtime,
                 :retry,
                 :usage,
                 :approval_handler,
                 :approval_gated?,
                 :sandbox,
                 :permissions,
                 :hook_registry,
                 :hook_env
               ])

      assert ctx.deps == deps
      assert ctx.principal == nil
      assert ctx.mcp_grants == %{}
      assert ctx.mcp_runtime == nil
      assert ctx.retry == 0
      assert ctx.usage == %Usage{}
      assert ctx.approval_handler == nil
      assert ctx.approval_gated? == false
      assert ctx.sandbox == nil
      assert ctx.permissions == nil
      assert ctx.hook_registry == nil
      assert ctx.hook_env == %{}
    end

    test "passes through all 12 options" do
      deps = %{database: :db}
      principal = %{tenant_id: "tenant_1", user_id: "user_1", role: :admin}
      mcp_grants = %{"docs" => ["get", "search"]}
      mcp_runtime = %{pool: :mcp_pool}
      usage = %Usage{requests: 5, total_tokens: 100}
      handler = fn %{name: "danger"} -> :reject end
      sandbox = %Sandbox.Policy{mode: :read_only, workspace_root: "/tmp/work"}
      permissions = %Permissions.Policy{mode: :strict, allow_names: MapSet.new(["file_read"])}
      hook_registry = Hook.Registry.new()
      hook_env = %{agent_name: "planner", task: "summarize"}

      ctx =
        RunContext.new(deps,
          principal: principal,
          mcp_grants: mcp_grants,
          mcp_runtime: mcp_runtime,
          retry: 3,
          usage: usage,
          approval_handler: handler,
          approval_gated?: true,
          sandbox: sandbox,
          permissions: permissions,
          hook_registry: hook_registry,
          hook_env: hook_env
        )

      assert ctx.deps == deps
      assert ctx.principal == principal
      assert ctx.mcp_grants == mcp_grants
      assert ctx.mcp_runtime == mcp_runtime
      assert ctx.retry == 3
      assert ctx.usage == usage
      assert ctx.approval_handler == handler
      assert ctx.approval_handler.(%{name: "danger"}) == :reject
      assert ctx.approval_gated? == true
      assert ctx.sandbox == sandbox
      assert ctx.permissions == permissions
      assert ctx.hook_registry == hook_registry
      assert ctx.hook_env == hook_env
    end
  end

  describe "struct access and Inspect" do
    test "enforces :deps key on struct construction" do
      assert_raise ArgumentError, ~r/the following keys must also be given.*:deps/, fn ->
        struct!(RunContext, [])
      end
    end

    test "allows accessing deps and pattern matching" do
      deps = %{database: MyApp.Database, value: 42}
      ctx = RunContext.new(deps)

      assert ctx.deps.database == MyApp.Database
      assert %RunContext{deps: %{value: 42}} = ctx
    end

    test "redacts sensitive deps and principal fields in inspect/1" do
      ctx =
        RunContext.new(%{api_key: "sk-live-secret-999", safe: "visible"},
          principal: %{tenant_id: "t1", user_id: "u1", access_token: "tok-secret-999"}
        )

      inspected = inspect(ctx)
      refute inspected =~ "sk-live-secret-999"
      refute inspected =~ "tok-secret-999"
      assert inspected =~ "visible"
    end
  end
end
