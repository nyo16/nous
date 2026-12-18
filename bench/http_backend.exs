# HTTP backend benchmark.
#
# Measures Nous.HTTP.Backend.Req across three
# scenarios: single small POST, 50-way parallel, and a large body.
#
# Run with (test env: plug_cowboy reaches the build through Bypass, which is
# `only: :test` so :dev no longer carries cowboy):
#
#     MIX_ENV=test mix run bench/http_backend.exs
#
# Spins up an in-process Cowboy server on a random port — the network is
# local loopback only, so the numbers reflect HTTP-client overhead
# (connection pooling, encode/decode, scheduler interaction), not
# real-world LLM latency.

{:ok, _} = Application.ensure_all_started(:plug_cowboy)
{:ok, _} = Application.ensure_all_started(:req)

alias Nous.HTTP.Backend.Req

# ----- In-process Plug server ------------------------------------------------

defmodule HTTPBackendBench.Server do
  @moduledoc false
  @behaviour Plug

  @small_resp JSON.encode!(%{"ok" => true, "data" => String.duplicate("b", 900)})
  @large_resp JSON.encode!(%{"echo" => String.duplicate("y", 256 * 1024)})

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    body =
      case Plug.Conn.get_req_header(conn, "x-scenario") do
        ["large"] -> @large_resp
        _ -> @small_resp
      end

    conn
    |> Plug.Conn.put_resp_header("content-type", "application/json")
    |> Plug.Conn.send_resp(200, body)
  end
end

{:ok, _} = Plug.Cowboy.http(HTTPBackendBench.Server, [], port: 0, ref: :http_backend_bench)
port = :ranch.get_port(:http_backend_bench)
url = "http://localhost:#{port}/v1/test"

# 1 KB JSON
small_body = %{"hello" => String.duplicate("a", 900)}
# 256 KB JSON
large_body = %{"data" => String.duplicate("x", 256 * 1024)}

# ----- Scenarios -------------------------------------------------------------

post = fn body, headers ->
  {:ok, _} = Req.post(url, body, headers, [])
  :ok
end

parallel = fn count, body, headers ->
  1..count
  |> Enum.map(fn _ -> Task.async(fn -> post.(body, headers) end) end)
  |> Task.await_many(30_000)
end

# ----- Run -------------------------------------------------------------------

Benchee.run(
  %{
    "Req — small_post" => fn -> post.(small_body, []) end,
    "Req — parallel_50" => fn -> parallel.(50, small_body, []) end,
    "Req — large_body" => fn -> parallel.(10, large_body, [{"x-scenario", "large"}]) end
  },
  warmup: 2,
  time: 10,
  print: [fast_warning: false],
  formatters: [
    {Benchee.Formatters.Console, comparison: false, extended_statistics: true}
  ]
)

:ok = Plug.Cowboy.shutdown(:http_backend_bench)
