defmodule Nous.AgentTest do
  use ExUnit.Case, async: true

  alias Nous.Agent

  @model "openai:gpt-4o-mini"

  describe "new/2" do
    test "reports all unknown option names without disclosing any values" do
      error =
        assert_raise ArgumentError, fn ->
          Nous.new(@model, api_key: "real-secret", api_token: "typo-secret", toolz: "tool-secret")
        end

      assert error.message =~ ":api_token"
      assert error.message =~ ":toolz"
      refute error.message =~ "secret"
    end

    test "directs runtime dependencies to run/3" do
      error = assert_raise ArgumentError, fn -> Agent.new(@model, deps: %{token: "secret"}) end
      assert error.message =~ ":deps"
      assert error.message =~ "Nous.run/3"
      refute error.message =~ "secret"
    end

    test "directs misplaced request parameters to :model_settings" do
      for key <- [:temperature, :max_tokens, :extra_body] do
        error = assert_raise ArgumentError, fn -> Nous.new(@model, [{key, "secret"}]) end
        assert error.message =~ inspect(key)
        assert error.message =~ ":model_settings"
        refute error.message =~ "secret"
      end
    end

    test "accepts agent settings alongside connection and provider options" do
      agent =
        Nous.new(@model,
          instructions: "Use the length tool.",
          name: "counter",
          tools: [&Nous.Tools.StringTools.string_length/2],
          validate_tool_names: true,
          plugins: [],
          hooks: [],
          skills: [],
          skill_dirs: ["skills"],
          deps_type: Map,
          output_type: %{length: :integer},
          structured_output: [max_retries: 2],
          prompt: "Measure this string.",
          mcp: %{},
          model_settings: %{temperature: 0.2, max_tokens: 50, extra_body: %{top_k: 5}},
          retries: 2,
          enable_todos: true,
          end_strategy: :exhaustive,
          behaviour_module: Nous.Agents.BasicAgent,
          fallback: ["ollama:qwen3"],
          router: nil,
          permissions: nil,
          sandbox: :read_only,
          code_mode: :native,
          parallel_tool_calls: true,
          max_iterations: 3,
          profile: nil,
          base_url: "https://gateway.example/v1",
          api_key: "gateway-key",
          organization: "org",
          project: "project",
          receive_timeout: 15_000,
          default_settings: %{seed: 123},
          stream_normalizer: Nous.StreamNormalizer.OpenAI,
          headers: %{"x-tenant" => "demo"}
        )

      assert agent.model_settings.extra_body == %{top_k: 5}
      assert agent.model.api_key == "gateway-key"
      assert agent.model.headers == [{"x-tenant", "demo"}]
      assert agent.model.default_settings == %{seed: 123}
      assert [%{name: "string_length", takes_ctx: true}] = agent.tools
      assert [%{provider: :ollama}] = agent.fallback
      assert agent.skills == ["skills"]
      assert agent.max_iterations == 3
    end

    test "accepts alternate prompts and provider-specific options" do
      agent =
        Agent.new("anthropic:claude-haiku-4-5",
          system_prompt: "Be brief.",
          beta: ["feature"],
          enable_long_context: true
        )

      assert agent.system_prompt == "Be brief."
      assert agent.model.beta == ["feature"]
      assert agent.model.enable_long_context

      handle = make_ref()
      local = Agent.new("llamacpp:local", llamacpp_model: handle)
      assert local.model.default_settings.llamacpp_model == handle
    end
  end
end
