# HTTP Backend Benchmark

Both scripts measure non-streaming POST requests through `Nous.HTTP.Backend.Req`
using Finch. The tables preserve **historical Req results**, not measurements
from a new run. Use the scripts to measure your own environment.

## Localhost

```sh
MIX_ENV=test mix run bench/http_backend.exs
```

The script uses an in-process Plug.Cowboy server on a random port. The test
environment supplies Cowboy through Bypass. Benchee warms up for 2 seconds
and measures each scenario for 10 seconds. One iteration includes the entire
batch of concurrent requests, not a single request within that batch.

Historical environment: Apple M1 Max, 10 cores, 64 GB RAM; Elixir 1.20-rc.4,
Erlang 28.2 (JIT enabled); Benchee `parallel: 1`.

| Scenario | Iterations/sec | Median | p99 |
|---|---:|---:|---:|
| `small_post` (1 KB) | 9,604 | 0.102 ms | 0.160 ms |
| `parallel_50` (1 KB × 50) | 719 | 1.35 ms | 1.64 ms |
| `large_body` (256 KB × 10) | 351 | 2.84 ms | 3.14 ms |

## OpenRouter

Set `OPENROUTER_API_KEY` in your environment, then run:

```sh
OPENROUTER_MODEL=nvidia/nemotron-nano-9b-v2:free OPENROUTER_MAX_TOKENS=8 \
  mix run bench/http_backend_real.exs
```

Choose an available model for your account. A complete run makes 26 calls:
one smoke request, 10 sequential requests spaced 4 seconds apart, then
three batches of five concurrent requests. The script pauses 20 seconds
before the parallel phase and 15 seconds between batches. Provider charges
and rate limits may apply. Latency statistics cover successful requests
only; the script reports rate limits and other errors separately.

Unlike the localhost benchmark, these times are per request and include
network and model latency. The historical runs used these two models:

| Model | Max tokens | Scenario | p50 | p95 | Mean |
|---|---:|---|---:|---:|---:|
| Nemotron 3 Nano 30B-A3B | 8 | Sequential | 416 ms | 1549 ms | 591 ms |
| Nemotron 3 Nano 30B-A3B | 8 | Parallel | 454 ms | 943 ms | 543 ms |
| Liquid LFM-2.5 1.2B Thinking | 300 | Sequential | 831 ms | 1004 ms | 820 ms |
| Liquid LFM-2.5 1.2B Thinking | 300 | Parallel | 1134 ms | 1389 ms | 1099 ms |

For streaming backpressure and pool configuration, see [HTTP Backends](../guides/http_backends.md).
