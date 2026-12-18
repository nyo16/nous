defmodule Nous.HTTP.BackendTest do
  use ExUnit.Case, async: true

  alias Nous.HTTP.Backend.Req

  setup do
    bypass = Bypass.open()
    {:ok, bypass: bypass, url: "http://localhost:#{bypass.port}/v1/test"}
  end

  test "decodes 2xx JSON responses", %{bypass: bypass, url: url} do
    Bypass.expect_once(bypass, "POST", "/v1/test", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert {:ok, %{"hello" => "world"}} = JSON.decode(body)

      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.resp(200, ~s({"ok": true, "n": 42}))
    end)

    assert {:ok, %{"ok" => true, "n" => 42}} = Req.post(url, %{"hello" => "world"}, [], [])
  end

  test "aborts an oversized error before JSON decoding", %{bypass: bypass, url: url} do
    limit = Nous.HTTP.Buffer.max_buffer_size()

    Bypass.expect_once(bypass, "POST", "/v1/test", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(400, :binary.copy("x", limit + 1))
    end)

    assert {:error, %{reason: :body_too_large, max_bytes: ^limit}} = Req.post(url, %{}, [], [])
  end

  test "does not inflate unsolicited compressed responses", %{bypass: bypass, url: url} do
    compressed = :zlib.gzip(~s({"ok":true}))

    Bypass.expect_once(bypass, "POST", "/v1/test", fn conn ->
      assert Plug.Conn.get_req_header(conn, "accept-encoding") in [[], ["identity"]]

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.put_resp_header("content-encoding", "gzip")
      |> Plug.Conn.resp(200, compressed)
    end)

    assert {:ok, ^compressed} = Req.post(url, %{}, [], [])
  end

  test "returns a decoded JSON body on 4xx", %{bypass: bypass, url: url} do
    Bypass.expect_once(bypass, "POST", "/v1/test", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.resp(400, ~s({"error": "bad request"}))
    end)

    assert {:error, %{status: 400, body: %{"error" => "bad request"}}} =
             Req.post(url, %{"x" => 1}, [], [])
  end

  test "returns a plain text body on 5xx", %{bypass: bypass, url: url} do
    Bypass.expect_once(bypass, "POST", "/v1/test", fn conn ->
      Plug.Conn.resp(conn, 503, "service unavailable")
    end)

    assert {:error, %{status: 503, body: "service unavailable"}} =
             Req.post(url, %{"x" => 1}, [], [])
  end

  test "accepts a per-request timeout", %{bypass: bypass, url: url} do
    Bypass.expect_once(bypass, "POST", "/v1/test", fn conn ->
      Plug.Conn.resp(conn, 200, "{}")
    end)

    assert {:ok, _} = Req.post(url, %{}, [], timeout: 5_000)
  end

  test "accepts :connect_timeout with a named Finch pool", %{bypass: bypass, url: url} do
    # Connection timeouts are set on the Finch pool, not on individual requests.
    Bypass.expect_once(bypass, "POST", "/v1/test", fn conn ->
      Plug.Conn.resp(conn, 200, "{}")
    end)

    assert {:ok, _} = Req.post(url, %{}, [], connect_timeout: 5_000)
  end

  test "returns transport error on connection refused", %{bypass: bypass, url: url} do
    Bypass.down(bypass)
    assert {:error, _} = Req.post(url, %{"x" => 1}, [], [])
  end

  test "dispatcher rejects malformed args with ArgumentError" do
    assert {:error, %ArgumentError{}} =
             Nous.Providers.HTTP.post("http://x", "not a map", [], backend: Req)
  end

  test "surfaces response headers in error tuple (e.g. Retry-After)",
       %{bypass: bypass, url: url} do
    Bypass.expect_once(bypass, "POST", "/v1/test", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("retry-after", "42")
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.resp(429, ~s({"error":{"message":"rate limited"}}))
    end)

    assert {:error, %{status: 429, headers: headers} = error} = Req.post(url, %{}, [], [])
    assert is_list(headers)
    assert {"retry-after", "42"} in headers
    assert Nous.Errors.RetryInfo.parse(error) == 42_000
  end

  test "extracts Vertex/Gemini RetryInfo from error body", %{bypass: bypass, url: url} do
    body =
      ~s({"error":{"code":429,"status":"RESOURCE_EXHAUSTED","details":[) <>
        ~s({"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"7s"}]}})

    Bypass.expect_once(bypass, "POST", "/v1/test", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.resp(429, body)
    end)

    assert {:error, error} = Req.post(url, %{}, [], [])
    assert Nous.Errors.RetryInfo.parse(error) == 7_000
  end

  test "passes custom headers through", %{bypass: bypass, url: url} do
    Bypass.expect_once(bypass, "POST", "/v1/test", fn conn ->
      assert ["Bearer test-token"] = Plug.Conn.get_req_header(conn, "authorization")
      assert ["custom-value"] = Plug.Conn.get_req_header(conn, "x-custom")
      Plug.Conn.resp(conn, 200, "{}")
    end)

    headers = [
      {"authorization", "Bearer test-token"},
      {"x-custom", "custom-value"}
    ]

    assert {:ok, _} = Req.post(url, %{}, headers, [])
  end
end
