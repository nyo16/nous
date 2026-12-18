defmodule Nous.HTTP.OptionalHackneyTest do
  # Start the isolated BEAM outside the parallel module load/coverage phase.
  use ExUnit.Case, async: false

  alias Nous.HTTP.{Backend, StreamBackend}
  alias Nous.Providers.HTTP

  test "missing Hackney falls back for both per-call and application selection" do
    # Isolate the code path: unloading hackney in the test VM could kill
    # active connections or disrupt the application's pool supervisors.
    {:ok, peer, _} = :peer.start_link(%{connection: :standard_io, args: [~c"+S", ~c"1"]})

    try do
      :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])
      true = :peer.call(peer, :code, :del_path, [:hackney])
      assert :non_existing = :peer.call(peer, :code, :which, [:hackney])
      {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:nous], 30_000)
      :peer.call(peer, System, :delete_env, ["NOUS_HTTP_BACKEND"])
      :peer.call(peer, System, :delete_env, ["NOUS_HTTP_STREAM_BACKEND"])

      bypass = Bypass.open()
      base = "http://127.0.0.1:#{bypass.port}"

      Bypass.expect(bypass, "POST", "/json", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, ~s({"ok":true}))
      end)

      Bypass.expect(bypass, "POST", "/sse", fn conn ->
        [agent] = Plug.Conn.get_req_header(conn, "user-agent")
        assert String.downcase(agent) =~ "req/"
        Plug.Conn.resp(conn, 200, "data: {\"ok\":true}\n\n")
      end)

      assert_fallback(peer, base, [backend: Backend.Hackney],
        stream_backend: StreamBackend.Hackney
      )

      :ok = :peer.call(peer, Application, :put_env, [:nous, :http_backend, Backend.Hackney])

      :ok =
        :peer.call(peer, Application, :put_env, [
          :nous,
          :http_stream_backend,
          StreamBackend.Hackney
        ])

      assert_fallback(peer, base, [], [])
    after
      :peer.stop(peer)
    end
  end

  defp assert_fallback(peer, base, post_opts, stream_opts) do
    assert {:ok, %{"ok" => true}} =
             :peer.call(peer, HTTP, :post, [base <> "/json", %{}, [], post_opts])

    # Execute the stream's closures on the same node that created them:
    # the local BEAM may have a different, coverage-instrumented module.
    assert {:ok, stream} = :peer.call(peer, HTTP, :stream, [base <> "/sse", %{}, [], stream_opts])
    assert [%{"ok" => true}] = :peer.call(peer, Enum, :to_list, [stream])
  end
end
