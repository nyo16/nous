defmodule Nous.Providers.OpenAICompatibleTest do
  use ExUnit.Case, async: false

  alias Nous.{Message, Model, ModelDispatcher}
  alias Nous.Providers.{OpenAI, OpenAICompatible}

  setup do
    clear_config(:openai_api_key)
    clear_config(:openai)
    clear_config(:openai_compatible)
    set_env("OPENAI_API_KEY", "openai-key")
    :ok
  end

  for {provider, config_key, env} <- [
        {:groq, :groq_api_key, "GROQ_API_KEY"},
        {:openrouter, :openrouter_api_key, "OPENROUTER_API_KEY"},
        {:together, :together_api_key, "TOGETHER_API_KEY"},
        {:mistral, :mistral_api_key, "MISTRAL_API_KEY"}
      ] do
    test "#{provider} uses its own key, preferring explicit options and then config" do
      model_name = "#{unquote(provider)}:test"
      clear_config(unquote(config_key))
      clear_config(unquote(provider))
      set_env(unquote(env), "vendor-key")

      model = Model.parse(model_name)
      provider = ModelDispatcher.provider_module(model.provider)
      assert model.api_key == "vendor-key"
      assert provider.api_key(base_url: model.base_url, api_key: model.api_key) == "vendor-key"

      Application.put_env(:nous, unquote(config_key), "configured-key")
      assert Model.parse(model_name).api_key == "configured-key"
      assert Model.parse(model_name, api_key: "explicit-key").api_key == "explicit-key"

      Application.delete_env(:nous, unquote(config_key))
      System.delete_env(unquote(env))
      model = Model.parse(model_name)
      assert is_nil(model.api_key)
      assert is_nil(provider.api_key(base_url: model.base_url, api_key: model.api_key))
    end
  end

  test "only a secure OpenAI endpoint can use implicit OpenAI credentials" do
    for provider <- [OpenAI, OpenAICompatible] do
      assert provider.api_key() == "openai-key"
      assert provider.api_key(base_url: "https://API.OPENAI.COM/v1") == "openai-key"
      assert provider.api_key(api_key: "override") == "override"

      for base <- [
            "https://api.openai.com.example/v1",
            "https://api.openai.com@other.example/v1",
            "https://other.example/api.openai.com",
            "http://api.openai.com/v1",
            "http://localhost:1234/v1"
          ] do
        assert is_nil(provider.api_key(base_url: base))
        assert provider.api_key(base_url: base, api_key: "local-key") == "local-key"
      end
    end

    assert is_nil(OpenAICompatible.api_key(api_key: nil))

    Application.put_env(:nous, :openai_api_key, "configured-key")
    assert OpenAI.api_key() == "configured-key"
    Application.put_env(:nous, :openai, base_url: "https://gateway.example/v1")
    assert is_nil(OpenAI.api_key())

    Application.delete_env(:nous, :openai_api_key)
    System.delete_env("OPENAI_API_KEY")
    assert is_nil(OpenAICompatible.api_key())
  end

  for prefix <- ["groq", "openai"] do
    test "#{prefix} omits OpenAI authorization on both request paths to a different host" do
      clear_config(:groq_api_key)
      set_env("GROQ_API_KEY", nil)
      # A runtime config can also have captured the environment key at boot.
      Application.put_env(:nous, :openai_api_key, "openai-key")
      bypass = Bypass.open()
      base = "http://localhost:#{bypass.port}/v1"
      model = Model.parse(unquote(prefix) <> ":test", base_url: base)
      messages = [Message.user("hi")]

      Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == []
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        if JSON.decode!(body)["stream"] do
          conn
          |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
          |> Plug.Conn.resp(200, """
          data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}

          data: [DONE]

          """)
        else
          response = %{
            choices: [%{message: %{role: "assistant", content: "ok"}, finish_reason: "stop"}]
          }

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.resp(200, JSON.encode!(response))
        end
      end)

      assert {:ok, %{content: "ok"}} = ModelDispatcher.request(model, messages, %{})
      assert {:ok, stream} = ModelDispatcher.request_stream(model, messages, %{})
      assert {:text_delta, "ok"} in Enum.to_list(stream)
    end
  end

  defp clear_config(key) do
    previous = Application.fetch_env(:nous, key)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:nous, key, value)
        :error -> Application.delete_env(:nous, key)
      end
    end)

    Application.delete_env(:nous, key)
  end

  defp set_env(key, value) do
    previous = System.get_env(key)
    on_exit(fn -> restore_env(key, previous) end)
    restore_env(key, value)
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)
end
