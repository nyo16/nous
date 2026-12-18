defmodule Nous.Memory.Embedding.OpenAITest do
  # The custom endpoint test changes OPENAI_API_KEY.
  use ExUnit.Case, async: false

  alias Nous.Memory.Embedding.OpenAI

  setup do
    bypass = Bypass.open()
    opts = [base_url: "http://127.0.0.1:#{bypass.port}/v1", api_key: "test-key", model: "tiny"]
    %{bypass: bypass, opts: opts}
  end

  test "embeds text using the configured model and API key", %{bypass: bypass, opts: opts} do
    Bypass.expect_once(bypass, "POST", "/v1/embeddings", fn conn ->
      assert ["Bearer test-key"] = Plug.Conn.get_req_header(conn, "authorization")
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert %{"input" => "text", "model" => "tiny"} = JSON.decode!(body)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, ~s({"data":[{"embedding":[0.25,0.5]}]}))
    end)

    assert {:ok, [0.25, 0.5]} = OpenAI.embed("text", opts)
  end

  test "does not send the ambient OpenAI key to a custom endpoint", %{bypass: bypass, opts: opts} do
    previous = System.get_env("OPENAI_API_KEY")
    System.put_env("OPENAI_API_KEY", "ambient-test-key")

    on_exit(fn ->
      if previous,
        do: System.put_env("OPENAI_API_KEY", previous),
        else: System.delete_env("OPENAI_API_KEY")
    end)

    owner = self()

    Bypass.stub(bypass, "POST", "/v1/embeddings", fn conn ->
      send(owner, :reached)
      Plug.Conn.resp(conn, 401, "")
    end)

    assert {:error, message} = OpenAI.embed("text", Keyword.delete(opts, :api_key))
    assert message =~ ":api_key"
    refute_received :reached
  end

  test "returns batch vectors in input order", %{bypass: bypass, opts: opts} do
    Bypass.expect_once(bypass, "POST", "/v1/embeddings", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert %{"input" => ["a", "bb"]} = JSON.decode!(body)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        ~s({"data":[{"index":1,"embedding":[2]},{"index":0,"embedding":[1]}]})
      )
    end)

    assert {:ok, [[1], [2]]} = OpenAI.embed_batch(["a", "bb"], opts)
  end

  test "returns a decoded non-200 error", %{bypass: bypass, opts: opts} do
    Bypass.expect_once(bypass, "POST", "/v1/embeddings", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(401, ~s({"error":"invalid key"}))
    end)

    assert {:error, %{status: 401, body: %{"error" => "invalid key"}}} =
             OpenAI.embed("text", opts)
  end

  test "does not forward the request on redirect", %{bypass: bypass, opts: opts} do
    Bypass.expect_once(bypass, "POST", "/v1/embeddings", fn conn ->
      conn |> Plug.Conn.put_resp_header("location", "/other") |> Plug.Conn.resp(307, "")
    end)

    assert {:error, %{status: 307}} = OpenAI.embed_batch(["text"], opts)
  end

  test "aborts an oversized response before decoding JSON", %{bypass: bypass, opts: opts} do
    limit = Nous.HTTP.Buffer.max_buffer_size()

    Bypass.expect_once(bypass, "POST", "/v1/embeddings", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, :binary.copy("x", limit + 1))
    end)

    assert {:error, %{reason: :body_too_large, max_bytes: ^limit}} = OpenAI.embed("text", opts)
  end
end
