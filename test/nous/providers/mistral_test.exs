defmodule Nous.Providers.MistralTest do
  # async: true — passes `:base_url` and `:api_key` explicitly on every call so
  # `MISTRAL_API_KEY` and global app config are never read or mutated.
  use ExUnit.Case, async: true

  alias Nous.Errors.ProviderError
  alias Nous.Message
  alias Nous.Model
  alias Nous.Providers.Mistral

  @api_key "mistral-test-key"

  setup do
    bypass = Bypass.open()
    %{bypass: bypass, base: "http://localhost:#{bypass.port}/v1"}
  end

  defp model(base, overrides \\ []) do
    struct!(
      %Model{
        provider: :mistral,
        model: "mistral-large-latest",
        base_url: base,
        api_key: @api_key,
        receive_timeout: 30_000
      },
      overrides
    )
  end

  defp read_json_body(conn) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    {JSON.decode!(raw), conn}
  end

  defp respond_json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_header("content-type", "application/json")
    |> Plug.Conn.resp(status, JSON.encode!(body))
  end

  defp text_response(text) do
    %{
      "id" => "cmpl-mistral-1",
      "model" => "mistral-large-latest",
      "choices" => [
        %{
          "index" => 0,
          "message" => %{"role" => "assistant", "content" => text},
          "finish_reason" => "stop"
        }
      ],
      "usage" => %{"prompt_tokens" => 4, "completion_tokens" => 5, "total_tokens" => 9}
    }
  end

  describe "macro-injected metadata" do
    test "exposes provider_id, default_base_url, default_env_key, and seed_param" do
      assert Mistral.provider_id() == :mistral
      assert Mistral.default_base_url() == "https://api.mistral.ai/v1"
      assert Mistral.default_env_key() == "MISTRAL_API_KEY"
      assert Mistral.seed_param() == "random_seed"
    end

    test "resolves base_url from explicit opts over default" do
      assert Mistral.base_url(base_url: "https://custom.mistral.example/v1") ==
               "https://custom.mistral.example/v1"
    end
  end

  describe "chat/2 URL, auth, and Mistral-specific params" do
    test "POSTs to /v1/chat/completions with a Bearer token", %{bypass: bypass, base: base} do
      Bypass.expect_once(bypass, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/v1/chat/completions"

        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer #{@api_key}"]
        assert Plug.Conn.get_req_header(conn, "x-api-key") == []
        assert Plug.Conn.get_req_header(conn, "x-goog-api-key") == []
        assert ["application/json" <> _] = Plug.Conn.get_req_header(conn, "content-type")

        {body, conn} = read_json_body(conn)
        assert body["model"] == "mistral-large-latest"
        assert body["messages"] == [%{"role" => "user", "content" => "bonjour"}]

        respond_json(conn, 200, text_response("salut"))
      end)

      params = %{
        "model" => "mistral-large-latest",
        "messages" => [%{"role" => "user", "content" => "bonjour"}]
      }

      assert {:ok, %{"id" => "cmpl-mistral-1"}} =
               Mistral.chat(params, base_url: base, api_key: @api_key)
    end

    test "omits the authorization header when api_key is not-needed", %{
      bypass: bypass,
      base: base
    } do
      Bypass.expect_once(bypass, fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == []
        respond_json(conn, 200, text_response("ok"))
      end)

      assert {:ok, _} =
               Mistral.chat(%{"model" => "mistral-small-latest", "messages" => []},
                 base_url: base,
                 api_key: "not-needed"
               )
    end

    test "passes safe_prompt, random_seed, and reasoning_mode through unchanged", %{
      bypass: bypass,
      base: base
    } do
      Bypass.expect_once(bypass, fn conn ->
        {body, conn} = read_json_body(conn)
        assert body["safe_prompt"] == true
        assert body["random_seed"] == 42
        assert body["reasoning_mode"] == true
        respond_json(conn, 200, text_response("ok"))
      end)

      params = %{
        "model" => "mistral-large-latest",
        "messages" => [%{"role" => "user", "content" => "hi"}],
        "safe_prompt" => true,
        "random_seed" => 42,
        "reasoning_mode" => true
      }

      assert {:ok, _} = Mistral.chat(params, base_url: base, api_key: @api_key)
    end

    test "rejects non-http base_url scheme" do
      assert_raise ArgumentError, ~r/invalid scheme "file"/, fn ->
        Mistral.chat(%{"model" => "mistral-small-latest", "messages" => []},
          base_url: "file:///etc/passwd",
          api_key: @api_key
        )
      end
    end
  end

  describe "request/3 body shape and Mistral-specific params" do
    test "maps :seed to random_seed and forwards safe_prompt via :extra_body", %{
      bypass: bypass,
      base: base
    } do
      Bypass.expect_once(bypass, fn conn ->
        assert conn.request_path == "/v1/chat/completions"
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer #{@api_key}"]

        {body, conn} = read_json_body(conn)
        assert body["model"] == "mistral-large-latest"
        assert body["random_seed"] == 1234
        refute Map.has_key?(body, "seed")
        assert body["safe_prompt"] == true
        assert body["temperature"] == 0.2

        respond_json(conn, 200, text_response("bonjour"))
      end)

      assert {:ok, %Message{role: :assistant, content: "bonjour"}} =
               Mistral.request(model(base), [Message.user("hi")], %{
                 seed: 1234,
                 temperature: 0.2,
                 extra_body: %{safe_prompt: true}
               })
    end

    test "sends tools and parses tool_calls responses in request/3", %{bypass: bypass, base: base} do
      Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
        {body, conn} = read_json_body(conn)
        assert [%{"type" => "function", "function" => %{"name" => "lookup"}}] = body["tools"]

        respond_json(conn, 200, %{
          "id" => "cmpl-mistral-tool",
          "model" => "mistral-large-latest",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{
                "role" => "assistant",
                "content" => "",
                "tool_calls" => [
                  %{
                    "id" => "call_abc",
                    "type" => "function",
                    "function" => %{"name" => "lookup", "arguments" => ~s({"q":"paris"})}
                  }
                ]
              },
              "finish_reason" => "tool_calls"
            }
          ],
          "usage" => %{"prompt_tokens" => 8, "completion_tokens" => 6, "total_tokens" => 14}
        })
      end)

      tools = [
        %{
          "type" => "function",
          "function" => %{
            "name" => "lookup",
            "description" => "Look up city info",
            "parameters" => %{"type" => "object", "properties" => %{"q" => %{"type" => "string"}}}
          }
        }
      ]

      assert {:ok, %Message{role: :assistant, tool_calls: [call]}} =
               Mistral.request(model(base), [Message.user("paris")], %{tools: tools})

      assert call["id"] == "call_abc"
      assert call["name"] == "lookup"
      assert call["arguments"] == %{"q" => "paris"}
    end

    test "request_stream/3 streams normalized events with Bearer auth", %{
      bypass: bypass,
      base: base
    } do
      Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer #{@api_key}"]
        {body, conn} = read_json_body(conn)
        assert body["stream"] == true
        assert body["random_seed"] == 99

        sse = """
        data: {"choices":[{"delta":{"content":"bon"},"finish_reason":null}]}

        data: {"choices":[{"delta":{"content":"jour"},"finish_reason":"stop"}]}

        data: [DONE]

        """

        conn
        |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
        |> Plug.Conn.resp(200, sse)
      end)

      assert {:ok, stream} =
               Mistral.request_stream(model(base), [Message.user("hi")], %{seed: 99})

      events = Enum.to_list(stream)
      assert {:text_delta, "bon"} in events
      assert {:text_delta, "jour"} in events
      assert Enum.any?(events, &match?({:finish, _}, &1))
    end
  end

  describe "chat_stream/2" do
    test "POSTs with stream: true and Bearer auth and emits parsed SSE chunks", %{
      bypass: bypass,
      base: base
    } do
      Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer #{@api_key}"]
        {body, conn} = read_json_body(conn)
        assert body["stream"] == true

        sse = """
        data: {"choices":[{"delta":{"content":"bon"}}]}

        data: {"choices":[{"delta":{"content":"jour"}}]}

        data: [DONE]

        """

        conn
        |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
        |> Plug.Conn.resp(200, sse)
      end)

      params = %{"model" => "mistral-large-latest", "messages" => []}
      assert {:ok, stream} = Mistral.chat_stream(params, base_url: base, api_key: @api_key)

      assert [
               %{"choices" => [%{"delta" => %{"content" => "bon"}}]},
               %{"choices" => [%{"delta" => %{"content" => "jour"}}]},
               {:stream_done, "stop"}
             ] = Enum.to_list(stream)
    end
  end

  describe "error mapping" do
    test "chat/2 surfaces 401 as {:error, %{status: 401, body: ...}}", %{
      bypass: bypass,
      base: base
    } do
      Bypass.expect_once(bypass, fn conn ->
        respond_json(conn, 401, %{"message" => "Unauthorized"})
      end)

      assert {:error, %{status: 401, body: %{"message" => "Unauthorized"}}} =
               Mistral.chat(%{"model" => "mistral-large-latest", "messages" => []},
                 base_url: base,
                 api_key: "bad-key"
               )
    end

    test "request/3 wraps 401 in ProviderError with status_code 401", %{
      bypass: bypass,
      base: base
    } do
      Bypass.expect_once(bypass, fn conn ->
        respond_json(conn, 401, %{"message" => "Unauthorized"})
      end)

      assert {:error, %ProviderError{provider: :mistral, status_code: 401}} =
               Mistral.request(model(base, api_key: "bad-key"), [Message.user("hi")], %{})
    end

    test "request/3 wraps 429 in ProviderError with status_code 429 and retry_after_ms", %{
      bypass: bypass,
      base: base
    } do
      Bypass.expect_once(bypass, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", "2")
        |> respond_json(429, %{"message" => "Requests rate limit exceeded"})
      end)

      assert {:error, %ProviderError{provider: :mistral, status_code: 429, retry_after_ms: 2_000}} =
               Mistral.request(model(base), [Message.user("hi")], %{})
    end

    test "request/3 wraps 500 in ProviderError with status_code 500", %{
      bypass: bypass,
      base: base
    } do
      Bypass.expect_once(bypass, fn conn ->
        respond_json(conn, 500, %{"message" => "Internal server error"})
      end)

      assert {:error, %ProviderError{provider: :mistral, status_code: 500}} =
               Mistral.request(model(base), [Message.user("hi")], %{})
    end
  end
end
