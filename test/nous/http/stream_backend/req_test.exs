defmodule Nous.HTTP.StreamBackend.ReqTest do
  use ExUnit.Case, async: true

  alias Nous.HTTP.StreamBackend.Req

  setup do
    bypass = Bypass.open()
    {:ok, bypass: bypass, url: "http://localhost:#{bypass.port}/v1/sse"}
  end

  defp send_sse(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("text/event-stream")
    |> Plug.Conn.send_resp(200, body)
  end

  test "consumes a multi-event SSE response", %{bypass: bypass, url: url} do
    body = """
    data: {"text":"hello"}

    data: {"text":" world"}

    data: [DONE]

    """

    Bypass.expect_once(bypass, "POST", "/v1/sse", fn conn -> send_sse(conn, body) end)

    {:ok, stream} =
      Req.stream(url, %{model: "x"}, [{"content-type", "application/json"}], [])

    events = Enum.to_list(stream)

    assert Enum.any?(events, &match?(%{"text" => "hello"}, &1))
    assert Enum.any?(events, &match?(%{"text" => " world"}, &1))
    assert Enum.any?(events, &match?({:stream_done, _}, &1))
  end

  test "does not consume another stream's messages or monitor", %{bypass: bypass, url: url} do
    Bypass.expect_once(bypass, "POST", "/v1/sse", &send_sse(&1, "data: {\"ok\":true}\n\n"))
    ref = make_ref()
    send(self(), {ref, {:chunk, "data: [DONE]\n\n"}})
    send(self(), {:DOWN, ref, :process, self(), :normal})
    send(self(), {ref, :done})

    assert {:ok, stream} = Req.stream(url, %{}, [], [])
    assert [%{"ok" => true}] = Enum.to_list(stream)
    assert_received {^ref, {:chunk, _}}
    assert_received {:DOWN, ^ref, :process, _, :normal}
    assert_received {^ref, :done}
  end

  test "emits {:stream_error, %{status: ...}} on non-2xx response", %{bypass: bypass, url: url} do
    Bypass.expect_once(bypass, "POST", "/v1/sse", fn conn ->
      Plug.Conn.send_resp(conn, 500, ~s({"error":"boom"}))
    end)

    {:ok, stream} = Req.stream(url, %{}, [], [])
    events = Enum.to_list(stream)

    assert Enum.any?(events, &match?({:stream_error, %{status: 500}}, &1))
  end

  test "halts cleanly when consumer breaks early via Stream.take/2", %{bypass: bypass, url: url} do
    Bypass.expect_once(bypass, "POST", "/v1/sse", fn conn ->
      events =
        1..100
        |> Enum.map_join("\n\n", fn i -> ~s(data: {"i":#{i}}) end)
        |> Kernel.<>("\n\n")

      send_sse(conn, events)
    end)

    {:ok, stream} = Req.stream(url, %{}, [], [])

    taken =
      stream
      |> Stream.reject(&match?({:stream_done, _}, &1))
      |> Enum.take(2)

    assert length(taken) == 2
  end

  test "emits stream_error when host is unreachable", %{bypass: bypass, url: url} do
    Bypass.down(bypass)
    {:ok, stream} = Req.stream(url, %{}, [], [])
    events = Enum.to_list(stream)

    assert Enum.any?(events, &match?({:stream_error, _}, &1))
  end

  test "ignores malformed JSON in data lines and continues", %{bypass: bypass, url: url} do
    body = """
    data: not-json-just-text

    data: {"text":"valid"}

    data: [DONE]

    """

    Bypass.expect_once(bypass, "POST", "/v1/sse", fn conn -> send_sse(conn, body) end)

    {:ok, stream} = Req.stream(url, %{}, [], [])
    events = Enum.to_list(stream)

    # Malformed line is filtered out as a parse_error; valid event is delivered.
    assert Enum.any?(events, &match?(%{"text" => "valid"}, &1))
    assert Enum.any?(events, &match?({:stream_done, _}, &1))
    refute Enum.any?(events, &match?({:parse_error, _}, &1))
  end
end
