defmodule Nous.Monitoring.TransportTest do
  use ExUnit.Case, async: true

  alias Nous.Monitoring.Transport

  @secret "private-key-never-display-in-errors"
  @project "private-project-id"
  @origin "https://collector.example"
  @langfuse [backend: :langfuse, secret_key: @secret, project_id: @project]

  test "rejects insecure or ambiguous destinations without echoing the URL" do
    for config <- [[backend: :otlp], @langfuse],
        endpoint <- [
          nil,
          "//collector.example",
          "http://collector.example",
          "http://127.0.0.1.example",
          "http://localhost.example",
          "https://#{@secret}@collector.example",
          "#{@origin}:65536",
          "#{@origin}/?token=#{@secret}",
          "#{@origin}/##{@secret}",
          "#{@origin}/\r\n#{@secret}"
        ] do
      assert_invalid(Keyword.put(config, :endpoint, endpoint))
    end

    assert_invalid(Keyword.put(@langfuse, :endpoint, @origin <> "/v1/traces"))
    assert_invalid(backend: :otlp, endpoint: @origin <> "/" <> @secret, session_key: @secret)
  end

  test "Langfuse requires a secret and project independent of the session key" do
    opts = Keyword.put(@langfuse, :endpoint, @origin)

    for field <- [:secret_key, :project_id],
        invalid <- [nil, :invalid, "", "not visible", "#{@secret}\n", <<255>>] do
      assert_invalid(Keyword.put(opts, field, invalid))
    end

    assert_invalid(Keyword.put(opts, :session_key, @secret))
  end

  test "rejects malformed, duplicate and unsafe OTLP headers without exposing credentials" do
    reserved = ~w(
      Host Content-Length Transfer-Encoding Connection Proxy-Connection Proxy-Authorization
      Proxy-Authenticate Keep-Alive Upgrade TE Trailer Expect Content-Type Content-Encoding
      Accept Accept-Encoding X-Forwarded-Host
    )

    for name <- reserved ++ ["", "Bad Name", "bad:header", "Transfer_Encoding", "x\r\ninject"] do
      assert_invalid(backend: :otlp, endpoint: @origin, headers: [{name, @secret}])
    end

    for headers <- [
          nil,
          %{"x-key" => @secret},
          [@secret],
          [authorization: @secret],
          [{"x-key", [@secret]}],
          [{"X-Key", @secret}, {"x-key", "other"}],
          [{"authorization", "Bearer #{@secret}\r\nX-Spoofed: true"}],
          [{"x-key", "#{@secret}\0"}],
          [{"x-key", "#{@secret}\t"}],
          [{"x-key", <<255>>}]
        ] do
      assert_invalid(backend: :otlp, endpoint: @origin, headers: headers)
    end

    assert_invalid(
      backend: :otlp,
      endpoint: @origin,
      session_key: @secret,
      headers: [{"authorization", "Bearer " <> @secret}]
    )
  end

  defp assert_invalid(opts) do
    error = assert_raise ArgumentError, fn -> Transport.new!(opts) end
    refute Exception.message(error) =~ @secret
    refute Exception.message(error) =~ @project
  end

  test "credentials are opaque and scoped to the destination on each JSON POST" do
    bypass = Bypass.open()
    origin = "http://localhost:#{bypass.port}"
    langfuse = Transport.new!(Keyword.put(@langfuse, :endpoint, origin <> "/"))

    otlp =
      Transport.new!(
        backend: :otlp,
        endpoint: origin <> "/custom/traces",
        headers: [{"Authorization", "Basic " <> @secret}, {"X-Private-Tenant", @project}]
      )

    Bypass.expect_once(bypass, "POST", "/custom/traces", fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Basic " <> @secret]
      assert Plug.Conn.get_req_header(conn, "x-private-tenant") == [@project]
      assert Plug.Conn.get_req_header(conn, "langfuse-project-id") == []
      assert Plug.Conn.get_req_header(conn, "x-langfuse-ingestion-version") == []
      acknowledge(conn)
    end)

    Bypass.expect_once(bypass, "POST", "/api/public/otel/v1/traces", fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer " <> @secret]
      assert Plug.Conn.get_req_header(conn, "langfuse-project-id") == [@project]
      assert Plug.Conn.get_req_header(conn, "x-langfuse-ingestion-version") == ["4"]
      assert Plug.Conn.get_req_header(conn, "x-private-tenant") == []
      acknowledge(conn)
    end)

    for transport <- [langfuse, otlp] do
      state = inspect(transport, limit: :infinity)
      refute state =~ @secret
      refute state =~ @project
      refute state =~ "x-private-tenant"
      assert :ok = Transport.deliver(transport, :post, %{resourceSpans: []})
      assert :error = Transport.deliver(transport, :put, %{input: "private"})
    end
  end

  defp acknowledge(conn) do
    assert Plug.Conn.get_req_header(conn, "content-type") == ["application/json"]
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    assert Jason.decode!(body) == %{"resourceSpans" => []}
    Plug.Conn.send_resp(conn, 200, "{}")
  end

  test "bare OTLP origin uses /v1/traces and accepts warnings but not rejected spans" do
    bypass = Bypass.open()
    origin = "http://127.0.0.1:#{bypass.port}"

    responses = [
      {200, "{}", :ok},
      {200, ~s({"partialSuccess":{}}), :ok},
      {200, ~s({"partialSuccess":{"rejectedSpans":"0","errorMessage":"warning"}}), :ok},
      {200, ~s({"partialSuccess":{"rejectedSpans":0}}), :ok},
      {200, ~s({"partialSuccess":{"rejectedSpans":"1"}}), :error},
      {200, ~s({"partialSuccess":{"rejectedSpans":2}}), :error},
      {200, ~s({"partialSuccess":true}), :error},
      {200, "not JSON", :error},
      {200, "[]", :error},
      {200, "{}" <> String.duplicate(" ", 65_535), :error},
      {202, "{}", :error},
      {307, "{}", :error},
      {503, "{}", :error}
    ]

    for {{status, body, expected}, index} <- Enum.with_index(responses) do
      path = if index == 0, do: "/v1/traces", else: "/collector/#{index}"
      endpoint = if index == 0, do: origin, else: origin <> path
      transport = Transport.new!(backend: :otlp, endpoint: endpoint)

      Bypass.expect_once(bypass, "POST", path, fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == []
        Plug.Conn.send_resp(conn, status, body)
      end)

      assert Transport.deliver(transport, :post, %{resourceSpans: []}) == expected
    end
  end
end
