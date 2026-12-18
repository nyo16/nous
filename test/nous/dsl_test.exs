defmodule Nous.DSLTest do
  use ExUnit.Case, async: true

  import Nous.DSL
  alias Nous.{Message, Tools, Usage}

  defmodule Dispatcher do
    def request(%{model: "offline"}, _, _),
      do: {:error, Nous.Errors.ModelError.exception(message: "offline")}

    def request(%{model: "backup"}, messages, _) do
      response =
        case List.last(messages) do
          %{role: :tool, content: content} ->
            Message.assistant(content)

          _ ->
            call = %{"id" => "1", "name" => "greet", "arguments" => %{"name" => "Ada"}}
            Message.assistant("", tool_calls: [call])
        end

      {:ok, %{response | metadata: %{usage: %Usage{}}}}
    end

    def request(%{model: "messages"}, messages, _) do
      text = Enum.map_join(messages, "|", &"#{&1.role}=#{&1.content}")
      {:ok, Message.assistant(text, metadata: %{usage: %Usage{}})}
    end

    def request_stream(_, _, _), do: {:error, :not_supported}
    def count_tokens(_), do: 0
  end

  defmodule ApprovedGreeting do
    @behaviour Nous.Tool.Behaviour
    alias Nous.Tool.ContextUpdate

    @impl true
    def metadata do
      %{
        name: "greet",
        description: "Greet the approved recipient",
        parameters: %{"type" => "object", "properties" => %{"name" => %{"type" => "string"}}},
        requires_approval: true,
        validate_args: false,
        timeout: 2_000
      }
    end

    @impl true
    def execute(_ctx, %{"name" => name}) do
      {:ok, "Hello #{name}", ContextUpdate.set(ContextUpdate.new(), :recipient, name)}
    end
  end

  defp greeting(prefix) do
    tool greet(name: :string), "Greet someone" do
      prefix <> name
    end
  end

  @tag :capture_log
  @tag :tmp_dir
  test "DSL, YAML and JSON use the same tool and run through failover", %{tmp_dir: dir} do
    greet = greeting("Hello ")
    Nous.ModelDispatcher.put_dispatcher(Dispatcher)

    agent =
      agent "greeter" do
        model "openai:offline"
        prompt "Greet Ada"
        instructions "Greet the user"
        tool greet
        tools [Tools.FileWrite]
        plugin Nous.Plugins.LoopGuard
        fallback ["openai:backup", "ollama:last"]
        model_settings temperature: 0.2
        max_iterations 3
      end

    yaml = """
    model: openai:offline
    name: greeter
    prompt: Greet Ada
    instructions: Greet the user
    tools: [greet, file_write]
    plugins: loop_guard
    fallback: [openai:backup, ollama:last]
    model_settings: {temperature: 0.2}
    max_iterations: 3
    """

    json =
      ~s({"model":"openai:offline","name":"greeter","prompt":"Greet Ada","instructions":"Greet the user","tools":["greet","file_write"],"plugins":"loop_guard","fallback":["openai:backup","ollama:last"],"model_settings":{"temperature":0.2},"max_iterations":3})

    for {ext, content} <- [{"yml", yaml}, {"yaml", yaml}, {"json", json}] do
      path = Path.join(dir, "agent." <> ext)
      File.write!(path, content)

      assert {:ok, ^agent} =
               Nous.load_agent(path,
                 tools: [Tools.FileWrite, greet],
                 plugins: %{"loop_guard" => Nous.Plugins.LoopGuard}
               )
    end

    assert agent.name == "greeter"
    assert agent.model.model == "offline"

    assert Enum.map(agent.fallback, &{&1.provider, &1.model}) == [
             openai: "backup",
             ollama: "last"
           ]

    assert [_, %{requires_approval: true}] = agent.tools
    assert {:ok, %{output: "Hello Ada"}} = Nous.run(agent)
  end

  test "inline tool parameters become a required schema and bind in the body" do
    agent =
      agent "Repeater", tools: [Tools.FileRead] do
        model "ollama:local"

        tool repeat(text: :string, times: :integer), "Repeat text" do
          String.duplicate(text, times)
        end

        fallback ["ollama:first", "ollama:second", "ollama:third"]
      end

    assert [%{module: Tools.FileRead}, repeat] = agent.tools
    assert Enum.map(agent.fallback, & &1.model) == ~w(first second third)
    assert repeat.parameters["required"] == ["text", "times"]
    assert repeat.parameters["properties"]["times"] == %{"type" => "integer"}
    assert repeat.function.(%{"text" => "hey", "times" => 2}) == "heyhey"
  end

  test "a zero-argument tool works on its own" do
    ping = tool(ping(), "Check availability", do: "pong")
    assert ping.function.(%{}) == "pong"
    assert ping.parameters == %{"properties" => %{}, "required" => [], "type" => "object"}
  end

  test "ambiguous fields and invalid tool declarations are rejected" do
    assert_raise ArgumentError, ~r/duplicate agent field fallback/, fn ->
      agent "Duplicate" do
        model "ollama:test"
        fallback []
        fallback ["ollama:backup"]
      end
    end

    assert_raise ArgumentError, ~r/unknown agent declaration/, fn ->
      Macro.expand_once(quote(do: agent("ollama:test", do: typo(3))), __ENV__)
    end

    assert_raise ArgumentError, ~r/unsupported type/, fn ->
      Macro.expand_once(quote(do: tool(echo(value: :atom), "Echo", do: value)), __ENV__)
    end
  end

  @tag :tmp_dir
  test "a file-selected module retains its execution settings and local context updates", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "approved.yml")
    File.write!(path, "model: openai:backup\nprompt: Greet someone\ntools: [greet]")

    agent = Nous.load_agent!(path, tools: [ApprovedGreeting])
    assert [%{requires_approval: true, timeout: 2_000, validate_args: false}] = agent.tools

    Nous.ModelDispatcher.put_dispatcher(Dispatcher)
    assert {:ok, denied} = Nous.run(agent)
    assert denied.output =~ "rejected"
    refute Map.has_key?(denied.context.deps, :recipient)

    edit = fn _call -> {:edit, %{"name" => "Grace"}} end
    assert {:ok, approved} = Nous.run(agent, approval_handler: edit)
    assert approved.output == "Hello Grace"
    assert approved.context.deps.recipient == "Grace"
  end

  test "explicit user input and messages take precedence over a reusable default" do
    Nous.ModelDispatcher.put_dispatcher(Dispatcher)

    agent =
      agent "Coach" do
        model "openai:messages"
        instructions "Be brief"
        prompt "Standup?"
      end

    assert {:ok, %{output: "system=Be brief|user=Standup?"}} = Nous.run(agent)
    assert {:ok, %{output: "system=Be brief|user=Override"}} = Nous.Agent.run(agent, "Override")

    assert {:ok, %{output: "system=Be brief|user=Message"}} =
             Nous.run(agent, messages: [Message.user("Message")])

    assert {:ok, %{output: "system=Be brief|user=Standup?"}} =
             Nous.Agent.run(agent, principal: %{tenant_id: "t", user_id: "u"})

    assert {:error, :prompt_required_with_context} = Nous.run(agent, context: %{})
    assert {:error, :prompt_required} = Nous.run(Nous.new("openai:messages"))
  end

  def contextual(ctx, args), do: {ctx.deps, args}

  test "positional lambda parameters follow the signature and capture local values" do
    prefix = "Value"
    ready = tool(ready(), fn -> true end)

    agent =
      agent "Tools" do
        model "openai:messages"
        tool ready
        tool render(value: :string), fn value -> "#{prefix} #{value}" end
        tool subtract(z: :number, a: :number), fn first, second -> first - second end
        tool &__MODULE__.contextual/2
      end

    assert [^ready, render, subtract, capture] = agent.tools
    assert ready.function.(%{})
    assert render.function.(%{"value" => "42"}) == "Value 42"
    assert subtract.function.(JSON.decode!(~s({"a":2,"z":11}))) == 9
    assert capture.takes_ctx
    assert capture.function.(Nous.RunContext.new(%{x: 1}), %{}) == {%{x: 1}, %{}}
    assert_raise ArgumentError, ~r/arity/, fn -> tool(echo(x: :string), fn -> "" end) end
  end

  test "named agents require one model and fallback takes one ordered list" do
    assert_raise ArgumentError, ~r/model/, fn -> agent("Empty", do: fallback([])) end

    assert_raise ArgumentError, ~r/duplicate agent field model/, fn ->
      agent "Repeated" do
        model "ollama:a"
        model "ollama:b"
      end
    end

    for fallback_value <- ["ollama:b", [3], ["ollama:"]] do
      assert_raise ArgumentError, ~r/fallback/, fn ->
        agent "Invalid" do
          model "ollama:a"
          fallback fallback_value
        end
      end
    end

    assert_raise ArgumentError, ~r/duplicate tool.*file_read/, fn ->
      agent "Duplicate tool" do
        model "ollama:a"
        tools [Tools.FileRead, Tools.FileRead]
      end
    end
  end

  @tag :tmp_dir
  test "file MCP selections require an explicit per-connection allowlist", %{tmp_dir: dir} do
    agent =
      agent "Support" do
        model "ollama:a"
        mcp docs: [:search, :fetch]
      end

    expected = %{"docs" => ["search", "fetch"]}
    assert agent.mcp == expected
    path = Path.join(dir, "agent.json")
    File.write!(path, JSON.encode!(%{name: "Support", model: "ollama:a", mcp: expected}))
    assert {:ok, ^agent} = Nous.load_agent(path, mcp: expected)
    policy = Nous.Permissions.build_policy(deny: ["memory_store"])

    assert {:ok, %{permissions: ^policy}} =
             Nous.load_agent(path, mcp: expected, permissions: policy)

    assert {:error, %ArgumentError{}} = Nous.load_agent(path)
    assert {:error, %ArgumentError{}} = Nous.load_agent(path, mcp: %{"docs" => ["search"]})
    File.write!(path, ~s({"model":"ollama:a","mcp":{"unregistered_alias_89191":[]}}))
    assert {:error, %ArgumentError{}} = Nous.load_agent(path, mcp: expected)
    assert_raise ArgumentError, fn -> String.to_existing_atom("unregistered_alias_89191") end
  end

  @tag :tmp_dir
  test "file model restrictions cover the entire fallback chain", %{tmp_dir: dir} do
    path = Path.join(dir, "agent.yml")
    File.write!(path, "model: openai:a\nfallback: [openai:b, ollama:c]\n")
    models = ["openai:a", "openai:b", "ollama:c"]

    assert {:ok, agent} =
             Nous.load_agent(path, allowed_models: models, allowed_providers: [:openai, "ollama"])

    assert Enum.map(agent.fallback, & &1.model) == ["b", "c"]

    for restrictions <- [
          [allowed_models: []],
          [allowed_models: ["openai:b", "ollama:c"]],
          [allowed_models: ["openai:a", "ollama:c"]],
          [allowed_providers: ["ollama"]],
          [allowed_models: models, allowed_providers: [:openai]],
          [allowed_providers: "openai"],
          [allowed_models: nil],
          [max_fallbacks: 1]
        ] do
      assert {:error, %ArgumentError{}} = Nous.load_agent(path, restrictions)
    end
  end

  @tag :tmp_dir
  test "file budgets reject excess and cannot be bypassed by omission", %{tmp_dir: dir} do
    path = Path.join(dir, "agent.json")

    definition = %{
      model: "openai:a",
      retries: 2,
      max_iterations: 3,
      model_settings: %{max_tokens: 8}
    }

    File.write!(path, JSON.encode!(definition))

    assert {:ok, %{retries: 2, max_iterations: 3, model_settings: %{max_tokens: 8}}} =
             Nous.load_agent(path, max_retries: 2, max_iterations: 3, max_tokens: 8)

    for {key, limit} <- [max_retries: 1, max_iterations: 2, max_tokens: 7] do
      assert {:error, %ArgumentError{} = error} = Nous.load_agent(path, [{key, limit}])
      assert Exception.message(error) =~ inspect(key)
    end

    File.write!(path, ~s({"model":"openai:a","model_settings":{"temperature":0.5}}))

    assert %{retries: 0, max_iterations: 2, model_settings: %{temperature: 0.5, max_tokens: 4}} =
             Nous.load_agent!(path, max_retries: 0, max_iterations: 2, max_tokens: 4)

    for invalid <- [max_retries: -1, max_iterations: 0, max_tokens: "10", max_fallbacks: nil] do
      assert {:error, %ArgumentError{}} = Nous.load_agent(path, [invalid])
    end
  end

  @tag :tmp_dir
  test "one-field file uses constructor defaults and accepts application connection settings", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "local.json")
    File.write!(path, ~s({"model":"custom:test"}))
    agent = Nous.load_agent!(path, model_options: [base_url: "http://localhost:9000/v1"])
    assert agent.model.base_url == "http://localhost:9000/v1"
    assert is_binary(agent.name)
    assert agent.tools == []
    assert agent.fallback == []
    File.write!(path, ~s({"model":"ollama:a","fallback":[]}))
    assert Nous.load_agent!(path).fallback == []
  end

  @tag :tmp_dir
  test "invalid files report the path and failing field", %{tmp_dir: dir} do
    for {ext, data, message} <- [
          {"json", "{", "invalid JSON"},
          {"yaml", "[", "invalid YAML"},
          {"yml", "model: openai:a\n---\nmodel: openai:b", "one YAML document"},
          {"txt", "", ".json"},
          {"json", "[]", "agent object"},
          {"json", "{}", "model"},
          {"json", ~s({"model":"openai:a","model":"openai:b"}), "duplicate field"},
          {"yaml", "model: openai:a\nmodel: openai:b", "duplicate field"},
          {"json", ~s({"model":"openai:"}), "model"},
          {"json", ~s({"model":"openai:test","fallback":[null]}), "fallback"},
          {"yaml", "model: openai:a\nfallback: openai:b", "fallback"},
          {"json", ~s({"model":"openai:test","max_iterations":false}), "max_iterations"},
          {"json", ~s({"model":"openai:test","permissions":{}}), "permissions"},
          {"json", ~s({"model":"openai:test","model_settings":{"bogus":7}}), "bogus"},
          {"yml", "model: openai:test\ntools: Elixir.System", "unknown tool"},
          {"yml", "model: openai:test\nplugins: Elixir.System", "unknown plugin"},
          {"yml", "model: openai:test\nunknown_agent_setting_78297: a",
           "unknown_agent_setting_78297"}
        ] do
      path = Path.join(dir, "invalid." <> ext)
      File.write!(path, data)
      assert {:error, %ArgumentError{} = error} = Nous.load_agent(path)
      assert Exception.message(error) =~ path
      assert Exception.message(error) =~ message
    end

    assert_raise ArgumentError, fn -> String.to_existing_atom("unknown_agent_setting_78297") end
    assert {:error, %File.Error{reason: :enoent}} = Nous.load_agent(Path.join(dir, "missing.yml"))
  end

  @tag :tmp_dir
  test "invalid remote selections fail during construction and file loading", %{tmp_dir: root} do
    path = Path.join(root, "agent.json")

    for selection <- [
          %{"docs" => []},
          %{"doc__s" => ["fetch"]},
          %{"docs" => [String.duplicate("x", 64)]}
        ] do
      assert_raise ArgumentError, ~r/mcp/i, fn ->
        agent "Reviewer" do
          model "ollama:test"
          mcp selection
        end
      end

      File.write!(path, JSON.encode!(%{"model" => "ollama:test", "mcp" => selection}))
      assert {:error, %ArgumentError{}} = Nous.load_agent(path, mcp: selection)
    end
  end
end
