#!/usr/bin/env elixir

# Nous AI - Streaming Backpressure
#
# Measure how far the Req/Finch producer can run ahead of a slow consumer.
# A loopback SSE server counts bytes handed to the socket and times each
# send. The consumer samples that counter as it processes each event.
#
# Offline: no provider, API key or extra dependency required.
#
#     mix run examples/advanced/streaming_backpressure.exs

IO.puts("=== Nous AI - Streaming Backpressure ===\n")

# ============================================================================
# Local SSE Server (:gen_tcp, no dependencies)
# ============================================================================

defmodule BackpressureLab.Server do
  @moduledoc false

  # Deliberately small socket buffers and inet-driver watermarks. With the
  # defaults, the kernel send buffer plus the port's own output queue absorb
  # megabytes before :gen_tcp.send/2 ever blocks, obscuring the effect
  # of the client's in-flight byte window.
  @listen_opts [
    :binary,
    packet: :raw,
    active: false,
    reuseaddr: true,
    backlog: 4,
    sndbuf: 4096,
    high_watermark: 8192,
    low_watermark: 4096
  ]

  @response_head "HTTP/1.1 200 OK\r\n" <>
                   "content-type: text/event-stream\r\n" <>
                   "cache-control: no-cache\r\n" <>
                   "transfer-encoding: chunked\r\n" <>
                   "connection: close\r\n\r\n"

  @doc """
  Listen on an ephemeral loopback port and serve exactly one request.

  `opts` is a map with `:frames`, `:frame_bytes`, `:produced` (an
  `:atomics` ref the caller polls) and `:t0` (a shared monotonic origin
  in microseconds). Returns `{:ok, port}`; the caller receives
  `{:server_request, user_agent}` and then `{:server_done, stats}`.
  """
  def start(opts) do
    {:ok, listen} = :gen_tcp.listen(0, [{:ip, {127, 0, 0, 1}} | @listen_opts])
    {:ok, port} = :inet.port(listen)
    owner = self()
    spawn_link(fn -> serve(listen, owner, opts) end)
    {:ok, port}
  end

  defp serve(listen, owner, opts) do
    {:ok, sock} = :gen_tcp.accept(listen, 15_000)
    :ok = :gen_tcp.close(listen)

    {head, rest} = read_head(sock, "")
    drain_request_body(sock, head, rest)
    send(owner, {:server_request, header(head, "user-agent")})

    :ok = :gen_tcp.send(sock, @response_head)
    stats = send_frames(sock, opts)
    :ok = :gen_tcp.send(sock, "0\r\n\r\n")
    send(owner, {:server_done, stats})

    # `connection: close`, so the client hangs up once it has the terminating
    # chunk. Waiting for that instead of closing with unread bytes still
    # queued avoids an RST that would truncate the tail of the body.
    _ = :gen_tcp.recv(sock, 0, 5_000)
    :gen_tcp.close(sock)
  rescue
    error -> send(owner, {:server_error, error})
  end

  # One HTTP chunk per SSE frame, timing every send. A send that takes
  # milliseconds is the producer being throttled: either the kernel send
  # buffer is full (nobody is draining the socket) or the inet driver's
  # output queue crossed its high watermark.
  defp send_frames(sock, %{frames: frames, frame_bytes: frame_bytes} = opts) do
    %{produced: produced, t0: t0} = opts
    filler = String.duplicate("x", filler_bytes(frame_bytes))

    init = %{
      blocked_us: 0,
      stalls: 0,
      first_send_ms: nil,
      last_send_ms: 0.0,
      first_stall_bytes: nil,
      sent_bytes: 0
    }

    Enum.reduce(1..frames, init, fn seq, acc ->
      frame = sse_frame(seq, filler)

      before = System.monotonic_time(:microsecond)
      :ok = :gen_tcp.send(sock, http_chunk(frame))
      took = System.monotonic_time(:microsecond) - before

      :atomics.add(produced, 1, frame_bytes)

      %{
        acc
        | blocked_us: acc.blocked_us + took,
          stalls: acc.stalls + if(took >= 1_000, do: 1, else: 0),
          first_send_ms: acc.first_send_ms || (before - t0) / 1000,
          last_send_ms: (before + took - t0) / 1000,
          first_stall_bytes:
            acc.first_stall_bytes || if(took >= 5_000, do: acc.sent_bytes, else: nil),
          sent_bytes: acc.sent_bytes + frame_bytes
      }
    end)
  end

  defp sse_frame(seq, filler) do
    ["data: {\"seq\":\"", pad(seq), "\",\"pad\":\"", filler, "\"}\n\n"]
  end

  # Padded so every frame is byte-identical in size and the consumer can
  # multiply instead of measuring.
  defp pad(seq), do: seq |> Integer.to_string() |> String.pad_leading(6, "0")

  defp filler_bytes(frame_bytes) do
    overhead = IO.iodata_length(sse_frame(1, ""))
    frame_bytes - overhead
  end

  defp http_chunk(iodata) do
    [Integer.to_string(IO.iodata_length(iodata), 16), "\r\n", iodata, "\r\n"]
  end

  defp read_head(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {pos, 4} ->
        {binary_part(acc, 0, pos), binary_part(acc, pos + 4, byte_size(acc) - pos - 4)}

      :nomatch ->
        {:ok, data} = :gen_tcp.recv(sock, 0, 15_000)
        read_head(sock, acc <> data)
    end
  end

  # Closing a socket that still has unread inbound bytes sends an RST and can
  # discard our own queued response, so the request body gets consumed even
  # though the demo has no use for it.
  defp drain_request_body(sock, head, rest) do
    want = content_length(head) - byte_size(rest)

    if want > 0 do
      _ = :gen_tcp.recv(sock, want, 15_000)
    end

    :ok
  end

  defp content_length(head) do
    case header(head, "content-length") do
      nil -> 0
      value -> String.to_integer(String.trim(value))
    end
  end

  defp header(head, name) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(fn line ->
      case String.split(line, ":", parts: 2) do
        [key, value] -> if String.downcase(key) == name, do: String.trim(value)
        _ -> nil
      end
    end)
  end
end

# ============================================================================
# The Measurement
# ============================================================================

frames = 200
frame_bytes = 64 * 1024
consumer_delay_ms = 12
total_bytes = frames * frame_bytes

mib = fn bytes -> :erlang.float_to_binary(bytes / 1_048_576, decimals: 2) <> " MiB" end
ms = fn value -> :erlang.float_to_binary(value * 1.0, decimals: 0) <> " ms" end

IO.puts("--- Workload ---")

IO.puts(
  "  frames                #{frames} x #{div(frame_bytes, 1024)} KiB = #{mib.(total_bytes)}"
)

IO.puts("  consumer              Process.sleep(#{consumer_delay_ms}) per parsed event")
IO.puts("  consumer-bound floor  ~#{frames * consumer_delay_ms} ms of sleep\n")

# Runs one pass end to end and returns the measurements. The consumer samples
# the server's :atomics byte counter on every event, so `produced` and
# `consumed` are two readings of the same instant in two different processes.
measure = fn ->
  produced = :atomics.new(1, signed: true)
  t0 = System.monotonic_time(:microsecond)

  {:ok, port} =
    BackpressureLab.Server.start(%{
      frames: frames,
      frame_bytes: frame_bytes,
      produced: produced,
      t0: t0
    })

  {:ok, stream} =
    Nous.Providers.HTTP.stream(
      "http://127.0.0.1:#{port}/v1/messages",
      %{"stream" => true},
      [],
      stream_backend: Nous.HTTP.StreamBackend.Req,
      timeout: 60_000
    )

  {samples, seen, errors} =
    Enum.reduce(stream, {[], 0, []}, fn
      {:stream_error, reason}, {samples, seen, errors} ->
        {samples, seen, [reason | errors]}

      {:stream_done, _reason}, acc ->
        acc

      _event, {samples, seen, errors} ->
        Process.sleep(consumer_delay_ms)
        seen = seen + 1

        sample = %{
          seq: seen,
          at_ms: (System.monotonic_time(:microsecond) - t0) / 1000,
          consumed: seen * frame_bytes,
          produced: :atomics.get(produced, 1)
        }

        {[sample | samples], seen, errors}
    end)

  consumer_wall_ms = (System.monotonic_time(:microsecond) - t0) / 1000

  # The server sends {:server_request, _} then {:server_done, _}; both were
  # queued behind the stream's own messages while the reduce ran.
  user_agent =
    receive do
      {:server_request, ua} -> ua
    after
      5_000 -> nil
    end

  server =
    receive do
      {:server_done, stats} -> stats
      {:server_error, error} -> %{error: error}
    after
      10_000 -> %{error: :server_timeout}
    end

  %{
    samples: Enum.reverse(samples),
    events: seen,
    errors: Enum.reverse(errors),
    consumer_wall_ms: consumer_wall_ms,
    user_agent: user_agent,
    server: server
  }
end

report = fn result ->
  IO.puts("--- Req/Finch (windowed producer) ---")
  IO.puts("  user-agent seen by the server: #{result.user_agent || "(none)"}")

  if result.errors != [] do
    IO.puts("  stream errors: #{inspect(result.errors)}")
  end

  IO.puts("")

  IO.puts("  event    t (ms)      consumed      produced         ahead")

  result.samples
  |> Enum.filter(fn %{seq: seq} -> seq == 1 or rem(seq, 25) == 0 end)
  |> Enum.each(fn s ->
    IO.puts(
      "  " <>
        String.pad_leading(Integer.to_string(s.seq), 5) <>
        String.pad_leading(:erlang.float_to_binary(s.at_ms, decimals: 0), 10) <>
        String.pad_leading(mib.(s.consumed), 14) <>
        String.pad_leading(mib.(s.produced), 14) <>
        String.pad_leading(mib.(s.produced - s.consumed), 14)
    )
  end)

  peak = result.samples |> Enum.map(&(&1.produced - &1.consumed)) |> Enum.max(fn -> 0 end)
  server = result.server

  IO.puts("")
  IO.puts("  events consumed                   #{result.events}")
  IO.puts("  consumer wall                     #{ms.(result.consumer_wall_ms)}")

  if Map.has_key?(server, :error) do
    IO.puts("  server                            error: #{inspect(server.error)}")
  else
    IO.puts(
      "  producer wall (1st->last send)    #{ms.(server.last_send_ms - server.first_send_ms)}"
    )

    IO.puts(
      "  producer blocked in gen_tcp.send  #{ms.(server.blocked_us / 1000)} across " <>
        "#{server.stalls} sends >= 1 ms"
    )

    IO.puts(
      "  wire bytes before 1st >=5ms stall " <>
        if(server.first_stall_bytes,
          do: mib.(server.first_stall_bytes),
          else: "(producer never stalled)"
        )
    )
  end

  IO.puts("  peak producer-ahead               #{mib.(peak)}")
  IO.puts("")

  if result.events != frames or result.errors != [] or Map.has_key?(server, :error) do
    raise "Incomplete stream; expected #{frames} events without errors"
  end
end

report.(measure.())

IO.puts("""
--- Reading the Numbers ---

  `ahead` is the server's sent payload minus the events processed so far.
  It includes socket buffers and partially parsed events, so it isn't an
  exact measurement of the consumer's mailbox.

  Req pauses at 8 MiB of in-flight chunks and resumes below 1 MiB. Look
  for `ahead` to shrink while the server stalls, then jump when the
  consumer has drained enough data. Timing depends on socket buffering.
""")

IO.puts("=== Demo Complete ===")
