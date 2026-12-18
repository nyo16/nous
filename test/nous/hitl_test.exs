defmodule Nous.HITLTest do
  use ExUnit.Case, async: true

  alias Nous.{Agent, Tool}
  alias Nous.Agent.Context
  alias Nous.Plugins.HumanInTheLoop
  alias Nous.Test.ScriptedDispatcher

  describe "Tool requires_approval option" do
    test "Tool struct accepts requires_approval: true" do
      tool =
        Tool.from_function(&dummy_tool/2,
          name: "risky_tool",
          description: "A risky tool",
          requires_approval: true
        )

      assert tool.requires_approval == true
    end

    test "Tool struct defaults requires_approval to false" do
      tool =
        Tool.from_function(&dummy_tool/2,
          name: "safe_tool",
          description: "A safe tool"
        )

      assert tool.requires_approval == false
    end
  end

  describe "HumanInTheLoop plugin before_run/2" do
    test "sets approval_handler on context when hitl_config has handler" do
      agent = Agent.new("openai:test-model")

      ctx =
        Context.new(
          deps: %{
            hitl_config: %{
              handler: fn _call -> :approve end,
              tools: ["send_email"]
            }
          }
        )

      result = HumanInTheLoop.before_run(agent, ctx)

      assert is_function(result.approval_handler)
    end

    test "does not set approval_handler when no hitl_config" do
      agent = Agent.new("openai:test-model")
      ctx = Context.new()

      result = HumanInTheLoop.before_run(agent, ctx)

      assert result.approval_handler == nil
    end

    test "does not set approval_handler when hitl_config has no handler" do
      agent = Agent.new("openai:test-model")
      ctx = Context.new(deps: %{hitl_config: %{tools: ["send_email"]}})

      result = HumanInTheLoop.before_run(agent, ctx)

      assert result.approval_handler == nil
    end
  end

  describe "HumanInTheLoop plugin before_request/3" do
    test "tags tools listed in hitl_config with requires_approval" do
      agent = Agent.new("openai:test-model")

      ctx =
        Context.new(
          deps: %{
            hitl_config: %{
              handler: fn _call -> :approve end,
              tools: ["send_email"]
            }
          }
        )

      email_tool = %Tool{
        name: "send_email",
        description: "Send email",
        parameters: %{"type" => "object", "properties" => %{}, "required" => []},
        function: &dummy_tool/2,
        requires_approval: false
      }

      safe_tool = %Tool{
        name: "search",
        description: "Search",
        parameters: %{"type" => "object", "properties" => %{}, "required" => []},
        function: &dummy_tool/2,
        requires_approval: false
      }

      {_ctx, tools} = HumanInTheLoop.before_request(agent, ctx, [email_tool, safe_tool])

      tagged_email = Enum.find(tools, &(&1.name == "send_email"))
      tagged_search = Enum.find(tools, &(&1.name == "search"))

      assert tagged_email.requires_approval == true
      assert tagged_search.requires_approval == false
    end

    test "does not tag tools when hitl_config.tools is empty" do
      agent = Agent.new("openai:test-model")
      ctx = Context.new(deps: %{hitl_config: %{handler: fn _call -> :approve end, tools: []}})

      tool = %Tool{
        name: "send_email",
        description: "Send email",
        parameters: %{"type" => "object", "properties" => %{}, "required" => []},
        function: &dummy_tool/2,
        requires_approval: false
      }

      {_ctx, tools} = HumanInTheLoop.before_request(agent, ctx, [tool])

      assert hd(tools).requires_approval == false
    end

    test "does not tag tools when hitl_config is absent" do
      agent = Agent.new("openai:test-model")
      ctx = Context.new(deps: %{})

      tool = %Tool{
        name: "send_email",
        description: "Send email",
        parameters: %{"type" => "object", "properties" => %{}, "required" => []},
        function: &dummy_tool/2,
        requires_approval: false
      }

      {_ctx, tools} = HumanInTheLoop.before_request(agent, ctx, [tool])

      assert hd(tools).requires_approval == false
    end
  end

  describe "approval handler responses via full agent run" do
    setup do
      ScriptedDispatcher.install(fn messages ->
        case ScriptedDispatcher.tool_results(messages) do
          [] -> {:tool_calls, [{"send_email", %{"input" => "test_value"}}]}
          [result] -> "Tool result: #{result}"
        end
      end)

      tool =
        Tool.from_function(&dummy_tool/2,
          name: "send_email",
          description: "Send an email",
          requires_approval: true
        )

      agent =
        Agent.new("openai:test-model",
          instructions: "Use tools",
          tools: [tool],
          plugins: [HumanInTheLoop]
        )

      %{agent: agent}
    end

    test "handler :approve allows tool execution", %{agent: agent} do
      {:ok, result} =
        Agent.run(agent, "hitl_tool_call_test",
          deps: %{
            hitl_config: %{
              handler: fn _call -> :approve end,
              tools: ["send_email"]
            }
          }
        )

      assert result.output =~ "Tool result: approved test_value"
    end

    test "handler :reject returns rejection message", %{agent: agent} do
      {:ok, result} =
        Agent.run(agent, "hitl_tool_call_test",
          deps: %{
            hitl_config: %{
              handler: fn _call -> :reject end,
              tools: ["send_email"]
            }
          }
        )

      # The tool result should contain the rejection message
      tool_msgs = Enum.filter(result.all_messages, &(&1.role == :tool))

      assert Enum.any?(tool_msgs, fn m -> m.content =~ "rejected" end),
             "Expected rejection message in tool results, got: #{inspect(Enum.map(tool_msgs, & &1.content))}"
    end

    test "handler {:edit, new_args} modifies tool arguments", %{agent: agent} do
      {:ok, result} =
        Agent.run(agent, "hitl_tool_call_test",
          deps: %{
            hitl_config: %{
              handler: fn _call -> {:edit, %{"input" => "edited_value"}} end,
              tools: ["send_email"]
            }
          }
        )

      assert result.output =~ "Tool result: approved edited_value"
    end

    test "default-DENY: rejects when no handler configured but tool requires approval" do
      # Security regression test for C-3: previously this proceeded (fail-open),
      # which made requires_approval: true a silent no-op for any agent that
      # didn't explicitly wire an approval_handler - one prompt-injected doc
      # away from RCE for tools like Bash/FileWrite.
      tool =
        Tool.from_function(&dummy_tool/2,
          name: "send_email",
          description: "Send an email",
          requires_approval: true
        )

      # No plugins, no approval_handler set on context.
      agent =
        Agent.new("openai:test-model",
          instructions: "Use tools",
          tools: [tool]
        )

      {:ok, result} = Agent.run(agent, "tool_call_test")

      assert result.output =~ "rejected"
      refute result.output =~ "Tool result: approved"
    end
  end

  defp dummy_tool(_ctx, %{"input" => input}), do: "approved #{input}"
end
