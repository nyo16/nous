defmodule Nous.StructuredOutputIntegrationTest do
  use ExUnit.Case, async: true

  alias Nous.{Agent, AgentRunner, Errors}
  alias Nous.Test.{CapturingDispatcher, ScriptedDispatcher}

  # --- Test Schema ---

  defmodule TestUser do
    use Ecto.Schema
    use Nous.OutputSchema

    @llm_doc "A user with name and age."
    @primary_key false
    embedded_schema do
      field(:name, :string)
      field(:age, :integer)
    end
  end

  defmodule TestScore do
    use Ecto.Schema
    use Nous.OutputSchema

    @primary_key false
    embedded_schema do
      field(:score, :float)
      field(:label, :string)
    end

    @impl true
    def validate_changeset(changeset) do
      changeset
      |> Ecto.Changeset.validate_number(:score,
        greater_than_or_equal_to: 0.0,
        less_than_or_equal_to: 1.0
      )
      |> Ecto.Changeset.validate_required([:label])
    end
  end

  @alice ~s({"name": "Alice", "age": 30})
  @bob ~s({"name": "Bob", "age": 25})
  @invalid_score ~s({"score": 2.0, "label": "test"})
  @valid_score ~s({"score": 0.8, "label": "test"})

  setup do
    %{model: "openai:test-model"}
  end

  describe "full agent run with Ecto schema output_type" do
    test "returns typed struct output", %{model: model} do
      ScriptedDispatcher.install([@alice])
      agent = Agent.new(model, output_type: TestUser)

      assert {:ok, result} = AgentRunner.run(agent, "structured_user")
      assert %TestUser{} = result.output
      assert result.output.name == "Alice"
      assert result.output.age == 30
    end

    test "system prompt includes schema instructions", %{model: model} do
      ScriptedDispatcher.install([@alice])

      agent =
        Agent.new(model,
          output_type: TestUser,
          instructions: "Be helpful"
        )

      assert {:ok, result} = AgentRunner.run(agent, "structured_user")
      prompt = ScriptedDispatcher.system_text(result.all_messages)
      assert prompt =~ ~s("name")
      assert prompt =~ ~s("age")
    end
  end

  describe "schemaless output_type" do
    test "returns map output", %{model: model} do
      ScriptedDispatcher.install([@bob])
      agent = Agent.new(model, output_type: %{name: :string, age: :integer})

      assert {:ok, result} = AgentRunner.run(agent, "schemaless_test")
      assert result.output.name == "Bob"
      assert result.output.age == 25
    end
  end

  describe "raw JSON schema output_type" do
    test "returns raw map output", %{model: model} do
      ScriptedDispatcher.install([~s({"answer": "hello world"})])

      agent =
        Agent.new(model,
          output_type: %{
            "type" => "object",
            "properties" => %{"answer" => %{"type" => "string"}}
          }
        )

      assert {:ok, result} = AgentRunner.run(agent, "raw_json_test")
      assert result.output["answer"] == "hello world"
    end
  end

  describe "choice output_type" do
    test "validates choice", %{model: model} do
      ScriptedDispatcher.install(["positive"])
      agent = Agent.new(model, output_type: {:choice, ["positive", "negative", "neutral"]})

      assert {:ok, result} = AgentRunner.run(agent, "choice_test")
      assert result.output == "positive"
    end
  end

  describe "validation retry" do
    test "retries on validation failure and succeeds", %{model: model} do
      ScriptedDispatcher.install([@invalid_score, @valid_score])

      agent =
        Agent.new(model,
          output_type: TestScore,
          structured_output: [max_retries: 3]
        )

      assert {:ok, result} = AgentRunner.run(agent, "retry_test")
      assert result.output.score == 0.8
      assert result.output.label == "test"
    end

    test "returns error when retries exhausted", %{model: model} do
      ScriptedDispatcher.install([@invalid_score])

      agent =
        Agent.new(model,
          output_type: TestScore,
          structured_output: [max_retries: 0]
        )

      assert {:error, %Errors.ValidationError{}} =
               AgentRunner.run(agent, "validation_fail")
    end
  end

  describe "provider params" do
    test "response_format is included in model settings for json_schema mode", %{model: model} do
      CapturingDispatcher.install(@alice)

      agent =
        Agent.new(model,
          output_type: TestUser,
          structured_output: [mode: :json_schema]
        )

      assert {:ok, _result} = AgentRunner.run(agent, "structured_user")
      assert_received {:model_request, _, %{response_format: %{"type" => "json_schema"}}}
    end
  end

  describe "plain text agent unaffected" do
    test "default output_type :string works as before", %{model: model} do
      ScriptedDispatcher.install(["plain text response"])
      agent = Agent.new(model, instructions: "Be helpful")

      assert {:ok, result} = AgentRunner.run(agent, "hello")
      assert is_binary(result.output)
    end
  end

  # ===================================================================
  # Per-Run Output Override Tests
  # ===================================================================

  describe "per-run output_type override" do
    test "overrides agent default :string with schema", %{model: model} do
      ScriptedDispatcher.install([@alice])
      agent = Agent.new(model, instructions: "Extract user info")
      # Agent defaults to output_type: :string
      assert agent.output_type == :string

      {:ok, result} =
        AgentRunner.run(agent, "structured_user override_test", output_type: TestUser)

      assert %TestUser{name: "Alice", age: 30} = result.output
    end

    test "overrides agent schema back to :string", %{model: model} do
      ScriptedDispatcher.install(["just plain text output"])
      agent = Agent.new(model, output_type: TestUser, instructions: "Be helpful")

      {:ok, result} =
        AgentRunner.run(agent, "plain_text override_to_string", output_type: :string)

      assert is_binary(result.output)
      assert result.output =~ "plain text"
    end

    test "per-run structured_output options override agent defaults", %{model: model} do
      ScriptedDispatcher.install([@invalid_score, @valid_score])

      agent =
        Agent.new(model,
          output_type: TestScore,
          instructions: "Score things",
          structured_output: [max_retries: 0]
        )

      # With max_retries: 0, validation_fail would error.
      # Override to max_retries: 2 so the retry succeeds.
      {:ok, result} =
        AgentRunner.run(agent, "retry_test score_override", structured_output: [max_retries: 2])

      assert %TestScore{score: 0.8} = result.output
    end

    test "agent is not mutated by per-run override", %{model: model} do
      ScriptedDispatcher.install([@alice])
      agent = Agent.new(model, output_type: :string, instructions: "Test")

      # Run with override
      {:ok, _result} =
        AgentRunner.run(agent, "structured_user override_test", output_type: TestUser)

      # Original agent unchanged
      assert agent.output_type == :string
    end

    test "override output_type to schemaless map", %{model: model} do
      ScriptedDispatcher.install([@bob])
      agent = Agent.new(model, instructions: "Extract data")

      {:ok, result} =
        AgentRunner.run(agent, "schemaless_test", output_type: %{name: :string, age: :integer})

      assert result.output.name == "Bob"
      assert result.output.age == 25
    end

    test "override output_type to choice", %{model: model} do
      ScriptedDispatcher.install(["positive"])
      agent = Agent.new(model, instructions: "Classify")

      {:ok, result} =
        AgentRunner.run(agent, "choice_test",
          output_type: {:choice, ["positive", "negative", "neutral"]}
        )

      assert result.output == "positive"
    end
  end

  # ===================================================================
  # {:one_of, ...} Output Type Tests
  # ===================================================================

  describe "one_of output_type" do
    test "selects matching schema from text response - TestUser", %{model: model} do
      ScriptedDispatcher.install([@alice])

      agent =
        Agent.new(model,
          output_type: {:one_of, [TestUser, TestScore]},
          instructions: "Classify or extract"
        )

      {:ok, result} = AgentRunner.run(agent, "one_of_user_test")
      assert %TestUser{name: "Alice", age: 30} = result.output
    end

    test "tries schemas in order until one validates", %{model: model} do
      ScriptedDispatcher.install([@valid_score, @alice])

      agent =
        Agent.new(model,
          output_type: {:one_of, [TestScore, TestUser]},
          instructions: "Classify or extract"
        )

      {:ok, result} = AgentRunner.run(agent, "one_of_score_test")
      assert %TestScore{score: 0.8, label: "test"} = result.output

      {:ok, result} = AgentRunner.run(agent, "one_of_user_test")
      assert %TestUser{name: "Alice", age: 30} = result.output
    end

    test "system prompt includes all schema descriptions", %{model: model} do
      ScriptedDispatcher.install([@alice])

      agent =
        Agent.new(model,
          output_type: {:one_of, [TestUser, TestScore]},
          instructions: "Classify or extract"
        )

      {:ok, result} = AgentRunner.run(agent, "one_of_user_test")
      prompt = ScriptedDispatcher.system_text(result.all_messages)
      assert prompt =~ "test_user"
      assert prompt =~ "test_score"
    end

    test "returns error when no schema matches (strict validation)", %{model: model} do
      ScriptedDispatcher.install([~s({"score": 2.0})])

      # TestScore has validate_changeset that rejects score > 1.0
      # Use only TestScore so there's no lenient fallback
      agent =
        Agent.new(model,
          output_type: {:one_of, [TestScore]},
          structured_output: [max_retries: 0],
          instructions: "Return data"
        )

      # one_of_nomatch_test returns {"score": 2.0} which fails TestScore validation
      # (score > 1.0 and label missing)
      {:error, %Errors.ValidationError{} = err} =
        AgentRunner.run(agent, "one_of_nomatch_test")

      assert err.message =~ "one_of"
    end

    test "works with per-run override to one_of", %{model: model} do
      ScriptedDispatcher.install([@alice])
      agent = Agent.new(model, instructions: "Flexible agent")

      {:ok, result} =
        AgentRunner.run(agent, "one_of_user_test", output_type: {:one_of, [TestUser, TestScore]})

      assert %TestUser{name: "Alice", age: 30} = result.output
    end
  end

  # ===================================================================
  # Synthetic Tool Call Filtering Tests
  # ===================================================================

  describe "synthetic tool call filtering" do
    test "synthetic tool calls are not executed as real tools", %{model: model} do
      ScriptedDispatcher.install([
        {:tool_calls, [{"__structured_output_test_user__", %{"name" => "Bob", "age" => 25}}]}
      ])

      agent =
        Agent.new(model,
          output_type: {:one_of, [TestUser, TestScore]},
          instructions: "Extract"
        )

      {:ok, result} = AgentRunner.run(agent, "synth tool call test")
      assert %TestUser{name: "Bob", age: 25} = result.output

      assert ScriptedDispatcher.tool_results(result.all_messages) == []
    end

    test "standard __structured_output__ synthetic calls are also filtered", %{model: model} do
      ScriptedDispatcher.install([
        {:tool_calls, [{"__structured_output__", %{"name" => "Charlie", "age" => 35}}]}
      ])

      agent =
        Agent.new(model,
          output_type: TestUser,
          instructions: "Extract"
        )

      {:ok, result} = AgentRunner.run(agent, "standard synth test")
      assert %TestUser{name: "Charlie", age: 35} = result.output

      assert ScriptedDispatcher.tool_results(result.all_messages) == []
    end

    test "real tool calls still execute alongside synthetic filtering", %{model: model} do
      ScriptedDispatcher.install([
        {:tool_calls, [{"get_data", %{}}]},
        ~s({"name": "DataResult", "age": 42})
      ])

      test_pid = self()

      get_data_tool = %Nous.Tool{
        name: "get_data",
        description: "Get data",
        function: fn _ctx, _args ->
          send(test_pid, :got_data)
          {:ok, "data"}
        end,
        parameters: %{"type" => "object", "properties" => %{}},
        takes_ctx: true,
        retries: 0,
        validate_args: false,
        requires_approval: false,
        tags: []
      }

      agent =
        Agent.new(model,
          output_type: TestUser,
          instructions: "Get data then extract",
          tools: [get_data_tool]
        )

      {:ok, result} = AgentRunner.run(agent, "mixed tool call test")
      assert_received :got_data
      assert %TestUser{name: "DataResult", age: 42} = result.output
    end
  end

  # ===================================================================
  # AgentRunner.apply_runtime_overrides/2 (tested indirectly)
  # ===================================================================

  describe "apply_runtime_overrides behavior" do
    test "output_type override applies to extraction", %{model: model} do
      ScriptedDispatcher.install(["just plain text output"])
      # Agent configured for TestUser but we override to :string
      agent = Agent.new(model, output_type: TestUser, instructions: "Test")

      {:ok, result} = AgentRunner.run(agent, "override_to_string", output_type: :string)
      assert is_binary(result.output)
    end

    test "structured_output override applies to retry logic", %{model: model} do
      ScriptedDispatcher.install([@invalid_score])

      # Agent has 0 retries, but we override to allow retries
      agent =
        Agent.new(model,
          output_type: TestScore,
          structured_output: [max_retries: 0],
          instructions: "Test"
        )

      # With max_retries: 0, this would fail
      assert {:error, %Errors.ValidationError{}} =
               AgentRunner.run(agent, "validation_fail")

      ScriptedDispatcher.install([@invalid_score, @valid_score])

      # With override to max_retries: 2, the retry succeeds
      {:ok, result} =
        AgentRunner.run(agent, "retry_test score_override", structured_output: [max_retries: 2])

      assert %TestScore{score: 0.8} = result.output
    end

    test "no override preserves agent defaults", %{model: model} do
      ScriptedDispatcher.install([@alice])
      agent = Agent.new(model, output_type: TestUser, instructions: "Test")

      {:ok, result} = AgentRunner.run(agent, "structured_user")
      assert %TestUser{} = result.output
    end
  end
end
