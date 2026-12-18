defmodule Nous.LLMTest do
  use ExUnit.Case, async: true

  alias Nous.Model
  alias Nous.Test.CapturingDispatcher

  defmodule FailingStreamDispatcher do
    @moduledoc false

    def request(_model, _messages, _settings),
      do: {:error, %Nous.Errors.ModelError{message: "boom", provider: :test}}

    def request_stream(_model, _messages, _settings),
      do: {:error, %Nous.Errors.ModelError{message: "boom", provider: :test}}
  end

  setup do
    CapturingDispatcher.install()
  end

  defp captured_models do
    receive do
      {:model_request, model, _settings} -> [model | captured_models()]
    after
      0 -> []
    end
  end

  describe "generate_text/3 passes receive_timeout to model" do
    test "with string model and receive_timeout option" do
      {:ok, _text} =
        Nous.LLM.generate_text("openai:gpt-4", "hi", receive_timeout: 300_000)

      [model] = captured_models()
      assert model.receive_timeout == 300_000
    end

    test "with string model uses provider default when receive_timeout not given" do
      {:ok, _text} = Nous.LLM.generate_text("openai:gpt-4", "hi")

      [model] = captured_models()
      # OpenAI default is 180_000 (3 minutes, bumped in 0.15.5)
      assert model.receive_timeout == 180_000
    end

    test "with string model for local provider uses its default" do
      {:ok, _text} = Nous.LLM.generate_text("lmstudio:qwen3", "hi")

      [model] = captured_models()
      # LM Studio default is 300_000: it JIT-loads a model on the first request
      # that names it, so a cold large model spends tens of seconds before its
      # first token.
      assert model.receive_timeout == 300_000
    end

    test "with %Model{} struct preserves receive_timeout" do
      model = Model.new(:openai, "gpt-4", receive_timeout: 600_000)
      {:ok, _text} = Nous.LLM.generate_text(model, "hi")

      [captured] = captured_models()
      assert captured.receive_timeout == 600_000
    end
  end

  describe "stream_text/3 passes receive_timeout to model" do
    test "with string model and receive_timeout option" do
      {:ok, stream} =
        Nous.LLM.stream_text("openai:gpt-4", "hi", receive_timeout: 300_000)

      # Consume the stream so the request is made
      _chunks = Enum.to_list(stream)

      [model] = captured_models()
      assert model.receive_timeout == 300_000
    end

    test "with string model uses provider default when receive_timeout not given" do
      {:ok, stream} = Nous.LLM.stream_text("openai:gpt-4", "hi")
      _chunks = Enum.to_list(stream)

      [model] = captured_models()
      # OpenAI default is 180_000 (3 minutes, bumped in 0.15.5)
      assert model.receive_timeout == 180_000
    end

    test "with %Model{} struct preserves receive_timeout" do
      model = Model.new(:openai, "gpt-4", receive_timeout: 600_000)
      {:ok, stream} = Nous.LLM.stream_text(model, "hi")
      _chunks = Enum.to_list(stream)

      [captured] = captured_models()
      assert captured.receive_timeout == 600_000
    end
  end

  describe "string models carry :headers" do
    test "generate_text/3 and stream_text/3 build the model with them" do
      headers = [{"cf-aig-gateway-id", "gw"}]

      {:ok, _text} = Nous.LLM.generate_text("openai:gpt-4", "hi", headers: headers)
      {:ok, stream} = Nous.LLM.stream_text("openai:gpt-4", "hi", headers: headers)
      _chunks = Enum.to_list(stream)

      assert [%Model{headers: ^headers}, %Model{headers: ^headers}] = captured_models()
    end

    test "they also carry the provider-scoped options and the stream normalizer" do
      opts = [
        organization: "org-1",
        project: "proj-1",
        enable_long_context: true,
        beta: ["pdfs-2024-09-25"],
        stream_normalizer: Nous.StreamNormalizer.OpenAI
      ]

      {:ok, _text} = Nous.LLM.generate_text("openai:gpt-4", "hi", opts)
      {:ok, stream} = Nous.LLM.stream_text("openai:gpt-4", "hi", opts)
      _chunks = Enum.to_list(stream)

      assert [_, _] = models = captured_models()

      for model <- models do
        assert %Model{
                 organization: "org-1",
                 project: "proj-1",
                 enable_long_context: true,
                 beta: ["pdfs-2024-09-25"],
                 stream_normalizer: Nous.StreamNormalizer.OpenAI
               } = model
      end
    end
  end

  describe "stream_text/3 with tools surfaces dispatcher errors" do
    test "emits an {:error, _} event instead of silently halting" do
      # Before fix: stream_text_with_tools silently :halt'd on Fallback error,
      # so the consumer saw a clean empty stream with no signal that the LLM
      # call had failed. Now an {:error, _} event is emitted before halt.
      Nous.ModelDispatcher.put_dispatcher(FailingStreamDispatcher)

      tool = %Nous.Tool{
        name: "noop",
        description: "no-op for test",
        parameters: %{type: "object", properties: %{}},
        function: fn _, _ -> {:ok, "x"} end,
        takes_ctx: false
      }

      {:ok, stream} = Nous.LLM.stream_text("openai:gpt-4", "hi", tools: [tool])
      events = Enum.to_list(stream)

      assert Enum.any?(events, fn
               {:error, _} -> true
               _ -> false
             end),
             "stream should emit an {:error, _} event when the dispatcher fails, got: #{inspect(events)}"
    end
  end

  describe "generate_text/3 tool-schema wire format" do
    test "gemini gets bare function declarations, not the OpenAI envelope" do
      tool = sample_tool()

      assert {:ok, "ok"} = Nous.LLM.generate_text("gemini:gemini-2.0-flash", "hi", tools: [tool])

      assert_received {:model_request, _, settings}
      assert settings.tools == [Nous.ToolSchema.to_gemini(tool)]
    end

    test "vertex_ai gets the same bare function declarations" do
      tool = sample_tool()

      assert {:ok, "ok"} =
               Nous.LLM.generate_text("vertex_ai:gemini-2.0-flash", "hi", tools: [tool])

      assert_received {:model_request, _, settings}
      assert settings.tools == [Nous.ToolSchema.to_gemini(tool)]
    end

    test "openai gets the OpenAI function envelope" do
      tool = sample_tool()

      assert {:ok, "ok"} = Nous.LLM.generate_text("openai:gpt-4", "hi", tools: [tool])

      assert_received {:model_request, _, settings}
      assert settings.tools == [Nous.Tool.to_openai_schema(tool)]
    end

    test "anthropic gets the atom-keyed input_schema form" do
      tool = sample_tool()

      assert {:ok, "ok"} =
               Nous.LLM.generate_text("anthropic:claude-haiku-4-5", "hi", tools: [tool])

      assert_received {:model_request, _, settings}
      assert settings.tools == [Nous.ToolSchema.to_anthropic(tool)]
    end
  end

  defp sample_tool do
    %Nous.Tool{
      name: "lookup",
      description: "Look something up",
      parameters: %{"type" => "object", "properties" => %{"q" => %{"type" => "string"}}},
      function: fn _, _ -> {:ok, "x"} end,
      takes_ctx: false
    }
  end
end
