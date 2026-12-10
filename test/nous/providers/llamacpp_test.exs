if Code.ensure_loaded?(LlamaCppEx) do
  defmodule Nous.Providers.LlamaCppTest do
    # The provider's option checks run before any llama.cpp call, so they need
    # no model on disk: each case below would otherwise reach LlamaCppEx, which
    # raises ArgumentError (crashing the run) on these inputs. The real model
    # round trips live in llamacpp_smoke_test.exs (`--only llama`).
    use ExUnit.Case, async: true

    alias Nous.Errors.{ConfigurationError, ProviderError}
    alias Nous.Message
    alias Nous.Model
    alias Nous.Providers.LlamaCpp

    @tool %{
      "type" => "function",
      "function" => %{
        "name" => "get_weather",
        "description" => "Get the weather",
        "parameters" => %{"type" => "object", "properties" => %{}}
      }
    }

    # Never handed to llama.cpp: every case errors before the NIF is called.
    @model Model.parse("llamacpp:local", llamacpp_model: :not_a_loaded_model)
    @messages [Message.user("hi")]

    defp both_paths(settings) do
      [
        LlamaCpp.request(@model, @messages, settings),
        LlamaCpp.request_stream(@model, @messages, settings)
      ]
    end

    test "a JSON schema together with tools is a ConfigurationError" do
      settings = %{tools: [@tool], json_schema: %{"type" => "object"}}

      for result <- both_paths(settings) do
        assert {:error, %ConfigurationError{message: message}} = result
        assert message =~ "while tools are offered"
      end
    end

    test "tool_choice \"none\" lets a JSON schema through with tools" do
      # llama.cpp leaves the tools out of the prompt then, so no tool-call
      # grammar competes with the schema's. The option checks pass and the
      # call goes on to dispatch, where the fake model reference (read as a
      # server name) fails as a ProviderError, not a ConfigurationError.
      settings = %{tools: [@tool], tool_choice: "none", json_schema: %{"type" => "object"}}

      assert {:error, %ProviderError{provider: :llamacpp, details: :noproc}} =
               LlamaCpp.request(@model, @messages, settings)
    end

    test "an invalid tool_choice is a ConfigurationError" do
      for result <- both_paths(%{tools: [@tool], tool_choice: "sometimes"}) do
        assert {:error, %ConfigurationError{message: message}} = result
        assert message =~ "invalid :tool_choice"
      end
    end

    test "tools that are not a list of tool maps are a ConfigurationError" do
      for tools <- ["get_weather", [@tool, "get_weather"], [%Nous.Usage{}]],
          result <- both_paths(%{tools: tools}) do
        assert {:error, %ConfigurationError{message: message}} = result
        assert message =~ "must be a list of OpenAI-shaped tool maps"
      end
    end

    test "exposes provider metadata" do
      assert LlamaCpp.provider_id() == :llamacpp
      assert LlamaCpp.default_base_url() == "local"
      assert LlamaCpp.default_env_key() == "LLAMACPP_MODEL_PATH"
      assert LlamaCpp.seed_param() == nil
    end

    test "chat/2 and chat_stream/2 return {:error, :use_request_api}" do
      assert LlamaCpp.chat(%{}) == {:error, :use_request_api}
      assert LlamaCpp.chat(%{}, []) == {:error, :use_request_api}
      assert LlamaCpp.chat_stream(%{}) == {:error, :use_request_api}
      assert LlamaCpp.chat_stream(%{}, []) == {:error, :use_request_api}
    end

    test "missing :llamacpp_model returns a ProviderError on request/3 and request_stream/3" do
      bare_model = Model.parse("llamacpp:local")

      for result <- [
            LlamaCpp.request(bare_model, @messages, %{}),
            LlamaCpp.request_stream(bare_model, @messages, %{})
          ] do
        assert {:error,
                %ProviderError{
                  provider: :llamacpp,
                  details: :missing_llamacpp_model,
                  message: message
                }} = result

        assert message =~ ":llamacpp_model"
      end
    end

    test ":llamacpp_model can be supplied in request settings" do
      bare_model = Model.parse("llamacpp:local")

      assert {:error, %ProviderError{provider: :llamacpp, details: :noproc}} =
               LlamaCpp.request(bare_model, @messages, %{llamacpp_model: :not_a_loaded_model})
    end

    test "an uncompilable :json_schema returns ConfigurationError on request/3 and request_stream/3" do
      bad_schema = %{
        "type" => "object",
        "properties" => %{"a" => %{"$ref" => "#/$defs/Missing"}},
        "required" => ["a"]
      }

      for result <- both_paths(%{json_schema: bad_schema}) do
        assert {:error,
                %ConfigurationError{
                  message: message,
                  details: %{provider: :llamacpp, json_schema: ^bad_schema}
                }} = result

        assert message =~ "cannot compile this JSON schema"
      end
    end

    test "maps sampling, thinking, grammar, and parallel_tool_calls options cleanly into LlamaCppEx" do
      # LlamaCppEx.chat_completion/3 validates every option key before touching
      # the server, so a bad mapping (e.g. forwarding :temperature instead of
      # :temp) would raise ArgumentError instead of reaching :noproc.
      valid_schema = %{
        "type" => "object",
        "properties" => %{"ok" => %{"type" => "boolean"}},
        "required" => ["ok"]
      }

      assert {:error, %ProviderError{provider: :llamacpp, details: :noproc}} =
               LlamaCpp.request(@model, @messages, %{
                 temperature: 0.3,
                 max_tokens: 128,
                 top_p: 0.9,
                 enable_thinking: false,
                 tools: [],
                 json_schema: valid_schema
               })

      assert {:error, %ProviderError{provider: :llamacpp, details: :noproc}} =
               LlamaCpp.request(@model, @messages, %{
                 tools: [@tool],
                 parallel_tool_calls: true,
                 enable_thinking: true
               })

      # Non-boolean parallel_tool_calls is ignored rather than crashing LlamaCppEx.
      assert {:error, %ProviderError{provider: :llamacpp, details: :noproc}} =
               LlamaCpp.request(@model, @messages, %{
                 tools: [@tool],
                 parallel_tool_calls: "ignored"
               })
    end

    test "accepts all valid tool_choice shapes and rejects invalid ones" do
      valid_choices = [
        nil,
        :auto,
        :none,
        :required,
        "auto",
        "none",
        "required",
        %{"type" => "function", "function" => %{"name" => "get_weather"}},
        %{type: "function", function: %{name: "get_weather"}}
      ]

      for choice <- valid_choices do
        settings =
          if is_nil(choice),
            do: %{tools: [@tool]},
            else: %{tools: [@tool], tool_choice: choice}

        assert {:error, %ProviderError{provider: :llamacpp, details: :noproc}} =
                 LlamaCpp.request(@model, @messages, settings)
      end

      for invalid <- [:invalid, %{"type" => "function", "function" => %{}}, 42] do
        for result <- both_paths(%{tools: [@tool], tool_choice: invalid}) do
          assert {:error, %ConfigurationError{message: message}} = result
          assert message =~ "invalid :tool_choice"
        end
      end
    end

    test "unknown string keys in settings, tools, tool_choice, and messages do not allocate atoms" do
      suffix = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      unknown_setting = "llama_unknown_setting_" <> suffix
      unknown_tool_key = "llama_unknown_tool_" <> suffix
      unknown_choice = "llama_unknown_choice_" <> suffix
      unknown_arg_key = "llama_unknown_arg_" <> suffix
      unknown_fn_name = "llama_unknown_fn_" <> suffix

      custom_tool = %{
        "type" => "function",
        "function" => %{
          "name" => unknown_fn_name,
          "description" => "Test tool",
          "parameters" => %{
            "type" => "object",
            "properties" => %{unknown_tool_key => %{"type" => "string"}}
          }
        }
      }

      messages = [
        Message.system("You are helpful"),
        Message.user("hi"),
        Message.assistant("calling",
          reasoning_content: "thinking",
          tool_calls: [%{id: "call_1", name: unknown_fn_name, arguments: %{unknown_arg_key => 1}}]
        ),
        Message.tool("call_1", "result", name: unknown_fn_name)
      ]

      assert {:error, %ProviderError{provider: :llamacpp, details: :noproc}} =
               LlamaCpp.request(@model, messages, %{
                 unknown_setting => "ignored",
                 tools: [custom_tool],
                 tool_choice: %{"type" => "function", "function" => %{"name" => unknown_fn_name}}
               })

      assert {:error, %ConfigurationError{}} =
               LlamaCpp.request(@model, messages, %{
                 tools: [custom_tool],
                 tool_choice: unknown_choice
               })

      for name <- [
            unknown_setting,
            unknown_tool_key,
            unknown_choice,
            unknown_arg_key,
            unknown_fn_name
          ] do
        assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
      end
    end

    describe "completion_to_map/1" do
      test "converts text completion with usage into an OpenAI-compatible map" do
        completion = %{
          id: "cmpl-local-1",
          choices: [
            %{
              index: 0,
              message: %{role: :assistant, content: "hello local"},
              finish_reason: "stop"
            }
          ],
          usage: %{prompt_tokens: 12, completion_tokens: 5, total_tokens: 17}
        }

        map = LlamaCpp.completion_to_map(completion)

        assert map == %{
                 "id" => "cmpl-local-1",
                 "object" => "chat.completion",
                 "choices" => [
                   %{
                     "index" => 0,
                     "message" => %{"role" => "assistant", "content" => "hello local"},
                     "finish_reason" => "stop"
                   }
                 ],
                 "usage" => %{
                   "prompt_tokens" => 12,
                   "completion_tokens" => 5,
                   "total_tokens" => 17
                 }
               }

        parsed = Nous.Messages.from_provider_response(map, :llamacpp)
        assert parsed.role == :assistant
        assert parsed.content == "hello local"
        assert parsed.metadata.usage.total_tokens == 17
      end

      test "converts tool calls and handles nil usage or nil message" do
        completion = %{
          id: "cmpl-local-2",
          choices: [
            %{
              index: 0,
              message: %{
                role: "assistant",
                content: nil,
                tool_calls: [
                  %{id: "call_1", function: %{name: "get_weather", arguments: ~s({"city":"NYC"})}}
                ]
              },
              finish_reason: "tool_calls"
            },
            %{index: 1, message: nil, finish_reason: nil}
          ],
          usage: nil
        }

        map = LlamaCpp.completion_to_map(completion)
        refute Map.has_key?(map, "usage")

        assert [first, second] = map["choices"]

        assert first["message"]["tool_calls"] == [
                 %{
                   "id" => "call_1",
                   "type" => "function",
                   "function" => %{"name" => "get_weather", "arguments" => ~s({"city":"NYC"})}
                 }
               ]

        assert second["message"] == %{"role" => "assistant", "content" => nil}

        parsed = Nous.Messages.from_provider_response(map, :llamacpp)

        assert [%{"id" => "call_1", "name" => "get_weather", "arguments" => %{"city" => "NYC"}}] =
                 parsed.tool_calls
      end
    end
  end
end
