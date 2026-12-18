# HTTP Backends

[Back to README](../../README.md#supported-providers)

Nous uses Req with Finch for both POST requests and streaming. No extra
dependency or configuration is needed. The two paths use the same Finch
pool by default, but you can replace either backend independently.

## Selecting a backend

`Nous.Providers.HTTP` checks the following settings in order:

| Priority | Non-streaming | Streaming |
|---|---|---|
| 1. Per-call option | `:backend` | `:stream_backend` |
| 2. Environment | `NOUS_HTTP_BACKEND` | `NOUS_HTTP_STREAM_BACKEND` |
| 3. Application config under `:nous` | `:http_backend` | `:http_stream_backend` |
| 4. Built-in default | `Nous.HTTP.Backend.Req` | `Nous.HTTP.StreamBackend.Req` |

Pass module names in Elixir. Environment variables accept `req` or the
fully qualified name of an available custom module, such as `MyApp.HTTPBackend`.
A custom backend implements `Nous.HTTP.Backend` (`post/4`) or
`Nous.HTTP.StreamBackend` (`stream/4`). For example, to use a custom backend
for POST requests while keeping the default for streams:

```elixir
# config/config.exs
config :nous, :http_backend, MyApp.HTTPBackend
```

To use Req explicitly for an individual request:

```elixir
alias Nous.Providers.HTTP

HTTP.post(url, body, headers, backend: Nous.HTTP.Backend.Req)
HTTP.stream(url, body, headers, stream_backend: Nous.HTTP.StreamBackend.Req)
```

## Connection pooling

Nous starts `Nous.Finch` with a default pool size of 50 and a pool count
of `min(System.schedulers_online(), 4)` per destination. Set `:finch_pools`
before startup to change these values, for example:

```elixir
config :nous, :finch_pools, %{default: [size: 20, count: 2]}
```

To use a separately supervised Finch instance, set `config :nous, :finch,
MyApp.Finch` or pass `finch_name: MyApp.Finch` per call.

## Streaming backpressure

The Req producer forwards chunks to the process enumerating the stream.
At 8 MiB of in-flight chunk payload it pauses socket reads until the
consumer drains the backlog below 1 MiB. These thresholds apply to chunks
awaiting receipt, not total process memory or the size of a response.
If the producer stays paused for 30 seconds, the stream reports
`{:stream_error, %{reason: :backpressure_overflow, inflight_bytes: n}}`.

To see the effect of a slow consumer without contacting a provider, run
`mix run examples/advanced/streaming_backpressure.exs` from the repository.
For non-streaming throughput and latency, see the
[HTTP backend benchmark report](../benchmarks/http_backend.md).
