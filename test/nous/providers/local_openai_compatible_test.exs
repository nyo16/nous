defmodule Nous.Providers.LocalOpenAICompatibleTest do
  # Base URL precedence depends on process-wide environment variables.
  use ExUnit.Case, async: false

  alias Nous.Providers.{LMStudio, SGLang, VLLM}

  @params %{
    "model" => "meta-llama/Llama-3-8B",
    "messages" => [%{"role" => "user", "content" => "hi"}]
  }

  for {provider, id, prefix, default, first_field} <- [
        {LMStudio, :lmstudio, "LMSTUDIO", "http://localhost:1234/v1", "content"},
        {SGLang, :sglang, "SGLANG", "http://localhost:30000/v1", "reasoning_content"},
        {VLLM, :vllm, "VLLM", "http://localhost:8000/v1", "reasoning"}
      ] do
    describe "#{id}" do
      @describetag provider: provider, env: "#{prefix}_BASE_URL"

      test "exposes the provider ID, default base URL and API key variable", %{provider: provider} do
        assert provider.provider_id() == unquote(id)
        assert provider.default_base_url() == unquote(default)
        assert provider.default_env_key() == unquote(prefix) <> "_API_KEY"
      end

      test "chat posts JSON to the explicit base URL ahead of the environment", %{
        provider: provider,
        env: env
      } do
        {bypass, base} = server()
        set_base_url(env, base <> "/decoy")

        Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
          assert ["application/json" <> _] = Plug.Conn.get_req_header(conn, "content-type")
          {:ok, raw, conn} = Plug.Conn.read_body(conn)
          assert {:ok, @params} = JSON.decode(raw)

          conn
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.resp(200, ~s({"id":"x","choices":[]}))
        end)

        assert {:ok, %{"id" => "x"}} = provider.chat(@params, base_url: base)
      end

      test "chat prefers the environment to the default URL", %{provider: provider, env: env} do
        {bypass, base} = server()
        set_base_url(env, base)

        Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
          Plug.Conn.resp(conn, 200, "{}")
        end)

        assert {:ok, _} = provider.chat(%{"model" => "m", "messages" => []})
      end

      test "chat_stream preserves #{first_field} and content deltas in order", %{
        provider: provider
      } do
        {bypass, base} = server()
        field = unquote(first_field)

        Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
          body = """
          data: {"choices":[{"delta":{"#{field}":"first"}}]}

          data: {"choices":[{"delta":{"content":" second"}}]}

          data: [DONE]

          """

          conn
          |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
          |> Plug.Conn.resp(200, body)
        end)

        assert {:ok, stream} = provider.chat_stream(@params, base_url: base)

        assert [
                 %{"choices" => [%{"delta" => %{^field => "first"}}]},
                 %{"choices" => [%{"delta" => %{"content" => " second"}}]},
                 {:stream_done, "stop"}
               ] = Enum.to_list(stream)
      end

      test "chat rejects non-HTTP schemes", %{provider: provider} do
        assert {:error, {:invalid_config, msg}} =
                 provider.chat(@params, base_url: "file:///etc/passwd")

        assert msg =~ "failed validation"
      end

      test "chat_stream rejects non-HTTP schemes", %{provider: provider} do
        assert {:error, {:invalid_config, _}} =
                 provider.chat_stream(@params, base_url: "file:///etc/passwd")
      end
    end
  end

  test "LM Studio forwards model headers on streamed requests" do
    {bypass, base} = server()

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
      assert Plug.Conn.get_req_header(conn, "x-tenant") == ["acme"]

      conn
      |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
      |> Plug.Conn.resp(
        200,
        "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\ndata: [DONE]\n\n"
      )
    end)

    model = Nous.Model.new(:lmstudio, "m", base_url: base, headers: [{"x-tenant", "acme"}])

    assert {:ok, stream} = LMStudio.request_stream(model, [Nous.Message.user("hi")], %{})
    assert {:text_delta, "hi"} in Enum.to_list(stream)
  end

  defp server do
    bypass = Bypass.open()
    {bypass, "http://localhost:#{bypass.port}/v1"}
  end

  defp set_base_url(env, url) do
    previous = System.get_env(env)

    on_exit(fn ->
      if previous, do: System.put_env(env, previous), else: System.delete_env(env)
    end)

    System.put_env(env, url)
  end
end
