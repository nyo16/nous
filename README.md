![Nous AI](https://raw.githubusercontent.com/nyo16/nous/master/images/header.jpeg)

# Nous

[![Hex.pm](https://img.shields.io/hexpm/v/nous.svg)](https://hex.pm/packages/nous)
[![HexDocs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/nous)
[![CI](https://github.com/nyo16/nous/actions/workflows/ci.yml/badge.svg)](https://github.com/nyo16/nous/actions/workflows/ci.yml)

Build LLM agents in Elixir. Pick a model, give it instructions, and choose which Elixir functions it can call. Nous validates the arguments, runs the tools, and sends their results back to the model until it answers.

```elixir
agent = Nous.new("openai:gpt-4o-mini", instructions: "Reply with just the French phrase I ask for.")
{:ok, reply} = Nous.run(agent, "How do I say good evening?")
IO.puts(reply.output)
# Bonsoir !
```

## Why Nous

- **Switch models without rewriting tools.** Use a hosted API or a local model, and set `fallback:` for transient failures.
- **Keep control in your app.** Require [approval](https://hexdocs.pm/nous/permissions.html) before a tool writes a file or runs a command.
- **Choose who owns the history.** Pass context between calls or let a [supervised session](https://hexdocs.pm/nous/sessions.html) handle it.
- **Test without an API key.** [Run a scripted agent with Nous Eval](https://hexdocs.pm/nous/evaluation.html) and compare results in CI.

## Installation

Add Nous to your application's dependencies and run `mix deps.get`. Use Elixir 1.18+ and OTP 27+.

```elixir
{:nous, "~> 0.25.0"}
```

Set `OPENAI_API_KEY` and start `iex -S mix` to follow along, or use a model on your local server such as `"ollama:qwen3"`.

## Quick start

### 1. Ask a model

For a single prompt you do not need an agent. `generate_text` returns the completed string. `stream_text` returns an enumerable of text chunks you can write as they arrive.

```elixir
model = "openai:gpt-4o-mini"
{:ok, text} = Nous.generate_text(model, "Explain OTP supervision in one sentence.")
IO.puts(text)

{:ok, chunks} = Nous.stream_text(model, "Give an example of a supervisor restarting a worker.")
Enum.each(chunks, &IO.write/1)
```

### 2. Give an agent a tool

With a tool-capable model, the agent can call your application for data. Put this module in `lib/my_app/weather.ex` or paste it into IEx. The forecasts are fixed, so you can tell whether the answer came from your function.

```elixir
defmodule MyApp.Weather do
  @forecasts %{"paris" => "sunny, 24°C", "oslo" => "light rain, 9°C", "tokyo" => "cloudy, 18°C"}

  def tool do
    Nous.Tool.from_function(&lookup/2,
      name: "get_weather",
      description: "Get the current weather for a city.",
      parameters: %{
        "type" => "object",
        "properties" => %{"city" => %{"type" => "string"}},
        "required" => ["city"]
      }
    )
  end

  defp lookup(_ctx, %{"city" => city}) do
    forecast = Map.get(@forecasts, String.downcase(city), "no forecast available")
    "#{city}: #{forecast}"
  end
end
```

```elixir
agent = Nous.new("openai:gpt-4o-mini", tools: [MyApp.Weather.tool()])
{:ok, result} = Nous.run(agent, "Use get_weather to check the weather in Tokyo.")
IO.puts(result.output)
result.usage.tool_calls
```

The answer should mention cloudy skies and 18°C. `tool_calls` counts how many times the model called your function, so a `0` means it answered without your data.

### 3. Continue the conversation

`Nous.new/2` returns a reusable configuration, and each `Nous.run/3` starts a fresh conversation. To continue one, pass the context from the previous result.

```elixir
{:ok, follow_up} = Nous.run(agent, "Would I need a jacket there?", context: result.context)
IO.puts(follow_up.output)
```

### 4. Return structured data

Set `output_type:` when another function consumes the answer. This extracts two fields and returns them as a map.

```elixir
extractor = Nous.new("openai:gpt-4o-mini", output_type: %{city: :string, celsius: :integer})
{:ok, %{output: forecast}} = Nous.run(extractor, "Tokyo will be cloudy today with a high of 18°C.")
forecast.celsius
# => 18
```

For an application record, use an embedded Ecto schema with changeset validations. [Structured output guide](https://hexdocs.pm/nous/structured_output.html)

### 5. Stream into LiveView

Capture the view's PID before starting a background task. Inside the task, run the agent with streaming enabled.

```elixir
Nous.run(agent, prompt, stream: true, notify_pid: view)
```

The view receives `{:agent_delta, text}` as the model writes, `{:tool_result, result}` when a tool finishes, and `{:agent_complete, result}` at the end. The [LiveView walkthrough](https://hexdocs.pm/nous/liveview_integration.html#quick-start) has the form, the event handlers, and the failure path.

For a conversation that outlives the view, start one `Nous.AgentServer` per session. The [sessions guide](https://hexdocs.pm/nous/sessions.html) covers PubSub, cancellation, and recovery.

## Supported providers

Use the same model string in the text helpers, `Nous.new/2`, and the DSL.

| Where the model runs | Provider prefixes | Setup |
|---|---|---|
| Hosted APIs | `openai:`, `anthropic:`, `gemini:`, `groq:`, `mistral:`, `openrouter:`, `together:` | Set the provider's API key. |
| Google Vertex AI | `vertex_ai:` | Configure your Google Cloud project and credentials. [Vertex AI setup](https://hexdocs.pm/nous/vertex_ai_setup.html) |
| Local model server | `ollama:`, `lmstudio:`, `vllm:`, `sglang:` | Start the server and use its loaded model ID. Pass `base_url:` for vLLM. |
| In the BEAM process | `llamacpp:` | Load a GGUF model with the optional `llama_cpp_ex` dependency and pass its handle as `llamacpp_model:`. |
| Other OpenAI-compatible endpoints | `custom:` | Supply the endpoint's base URL and credentials if required. [Custom providers](https://hexdocs.pm/nous/custom_providers.html) |

With `qwen3` available in Ollama, `Nous.generate_text("ollama:qwen3", "Hello!")` runs locally. Set `fallback:` to an ordered list of backup models to retry eligible provider failures, such as rate limits. [Provider configuration](https://hexdocs.pm/nous/providers.html) · [Fallback chains](https://hexdocs.pm/nous/fallback.html)

## Monitor agent runs in Nous UI, Langfuse or an OTLP collector

Create an `events:write` project key in Nous UI. Set `NOUS_UI_URL` to the dashboard's HTTPS origin (or `http://127.0.0.1:4000` locally) and `NOUS_UI_API_KEY` to the key in the application running Nous. Add this to `config/runtime.exs` and restart the application:

```elixir
config :nous, :monitoring,
  enabled: true,
  endpoint: System.fetch_env!("NOUS_UI_URL"),
  api_key: System.fetch_env!("NOUS_UI_API_KEY")
```

Nous automatically reports run status, timing, model and tool activity, and usage to that project. No extra dependency or manual startup is needed. Monitoring is off by default. When enabled, prompt and answer text stays private unless you explicitly [opt into capture](https://hexdocs.pm/nous/Nous.Monitoring.html).

For Langfuse instead, use your project's regional origin, project ID and secret key:

```elixir
config :nous, :monitoring,
  enabled: true,
  backend: :langfuse,
  endpoint: "https://cloud.langfuse.com",
  project_id: System.fetch_env!("LANGFUSE_PROJECT_ID"),
  secret_key: System.fetch_env!("LANGFUSE_SECRET_KEY")
```

Langfuse and OTLP receive metadata only. See the [observability guide](docs/guides/observability.md#langfuse-and-otlp) for a custom collector or simultaneous delivery.

For the full stream of core and Eval telemetry plus live session appends, configure [event sinks](docs/guides/observability.md#event-sinks). Kafka, Google Cloud Pub/Sub via [pubsub_grpc](https://hex.pm/packages/pubsub_grpc) and custom `Nous.EventSink` adapters can run together. Message text is **off by default** and controlled separately per sink.

## Choose a guide

Start with [Getting started](https://hexdocs.pm/nous/getting_started.html) for the agent loop. Add only the features your app needs.

| I want to… | Guide | Optional dependencies |
|---|---|---|
| Define a tool or connect to an MCP server | [Tools](https://hexdocs.pm/nous/tool_development.html) · [DSL, YAML and MCP](https://hexdocs.pm/nous/agent_definitions.html) | [`conduit_mcp`](https://hex.pm/packages/conduit_mcp) for MCP; `net_runner >= 1.4.1` for Bash and command hooks |
| Stream replies and cancel runs | [LiveView](https://hexdocs.pm/nous/liveview_integration.html) · [Sessions](https://hexdocs.pm/nous/sessions.html) | `phoenix_pubsub` for broadcasts |
| Remember preferences or search documents | [Memory](https://hexdocs.pm/nous/memory.html) · [Knowledge base](https://hexdocs.pm/nous/knowledge_base.html) | None for ETS; `exqlite` or `duckdbex` for persistent memory |
| Coordinate multiple agents | [Workflows](https://hexdocs.pm/nous/workflows.html) · [Teams](https://hexdocs.pm/nous/teams.html) | None |
| Review tool calls and trace failures | [Permissions](https://hexdocs.pm/nous/permissions.html) · [Observability](https://hexdocs.pm/nous/observability.html) | `prom_ex` for Prometheus |
| Compare two prompts or models | [Evaluation](https://hexdocs.pm/nous/evaluation.html) · [Profiles](https://hexdocs.pm/nous/profiles.html) | None for file storage; `exqlite` or `duckdbex` for databases |

[All guides](https://hexdocs.pm/nous/guides_index.html) · [Runnable examples](https://hexdocs.pm/nous/examples_overview.html) · [Troubleshooting](https://hexdocs.pm/nous/troubleshooting.html)

Eval is included in `nous` and starts on first use. Try the [offline weather task](https://github.com/nyo16/nous/blob/master/examples/eval/basic.exs) without a model server or API key.

## Status and versioning

Nous is pre-1.0. Breaking changes and raised dependency floors ship only in minor releases (`0.x.0`) and are listed under **Breaking** in the [changelog](CHANGELOG.md), so `~> 0.25.0` takes patch releases only. The [migration guide](https://hexdocs.pm/nous/migration_guide.html) covers each upgrade.

## Run in Livebook

Open a notebook: [Intro to Nous](https://livebook.dev/run?url=https%3A%2F%2Fraw.githubusercontent.com%2Fnyo16%2Fnous%2Fmaster%2Fnotebooks%2F01_intro_to_nous.livemd) · [Tools and agents](https://livebook.dev/run?url=https%3A%2F%2Fraw.githubusercontent.com%2Fnyo16%2Fnous%2Fmaster%2Fnotebooks%2F02_tools_and_agents.livemd) · [Retrieval and knowledge bases](https://livebook.dev/run?url=https%3A%2F%2Fraw.githubusercontent.com%2Fnyo16%2Fnous%2Fmaster%2Fnotebooks%2F03_rag_knowledge_base.livemd).

## Contributing

[Development setup and checks](https://github.com/nyo16/nous/blob/master/CONTRIBUTING.md) · [Coding-agent instructions](AGENTS.md)

## License

Apache 2.0 - see [LICENSE](https://github.com/nyo16/nous/blob/master/LICENSE)

## Credits

- Inspired by [Pydantic AI](https://ai.pydantic.dev/): Nous brings the same agent-shaped API to Elixir, on OTP for supervision and Phoenix for the UI.
- HTTP: [Req](https://github.com/wojtekmach/req) + [Finch](https://github.com/sneako/finch)
