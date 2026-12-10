![Nous AI](images/header.jpeg)

# Nous AI

Nous is an AI agent framework for Elixir and OTP. Give an agent a job in one line, then send it a message.

```elixir
agent = Nous.new("openai:gpt-4o-mini", instructions: "Reply with just the French phrase I ask for.")
{:ok, reply} = Nous.run(agent, "How do I say good evening?")
IO.puts(reply.output)
# Bonsoir !
```

[Continue the conversation](#continue-the-conversation), [give the agent an Elixir function as a tool](#give-the-agent-a-tool), or [stream its answer into LiveView](#stream-the-run-into-liveview). For longer-lived applications, Nous can [supervise agent sessions](#taking-an-agent-into-production), [search memory and coordinate agents](#memory-research-and-workflows), and [check for regressions offline](#check-tool-use-offline).

[Hex package](https://hex.pm/packages/nous) · [API reference](https://hexdocs.pm/nous/api-reference.html) · [Changelog](CHANGELOG.md)

## Installation

Add Nous to your application's dependencies and run `mix deps.get`. Use Elixir 1.18+ and OTP 27+.

```elixir
{:nous, "~> 0.21.2"}
```

For the live walkthrough, set `OPENAI_API_KEY` and start `iex -S mix`, or use a model on your local server. To try the weather agent without credentials, jump to [the offline check](#check-tool-use-offline).

## Quick Start

### Continue the conversation

`Nous.new/2` returns a reusable configuration. Each `Nous.run/3` starts a fresh conversation by default. To continue the translator example in IEx, pass the context from its last reply.

```elixir
{:ok, morning} = Nous.run(agent, "Make that a morning greeting.", context: reply.context)
IO.puts(morning.output)
# Bonjour !
```

### Let a session remember the conversation

For a chat, start a `Nous.AgentServer` once per conversation. Send both messages to the same process and it keeps the history in memory. This IEx example uses Phoenix PubSub to receive each reply. Add `{:phoenix_pubsub, "~> 2.1"}` to your dependencies if needed.

```elixir
{:ok, _} = Supervisor.start_link([{Phoenix.PubSub, name: Demo.PubSub}], strategy: :one_for_one)
session_id = "french-practice"
:ok = Nous.PubSub.subscribe(Demo.PubSub, Nous.PubSub.agent_topic(session_id))

{:ok, chat} =
  Nous.AgentDynamicSupervisor.start_agent(
    session_id,
    %{
      model: "openai:gpt-4o-mini",
      instructions: "Reply with just the French phrase I ask for."
    },
    pubsub: Demo.PubSub
  )

for question <- ["How do I say good evening?", "Make that a morning greeting."] do
  :ok = Nous.AgentServer.followup(chat, question)

  receive do
    {:agent_response, phrase} -> IO.puts(phrase)
    {:agent_error, reason} -> raise "Translation failed: #{inspect(reason)}"
  after
    60_000 -> raise "Timed out waiting for a translation"
  end
end
# Bonsoir !
# Bonjour !
```

In a Phoenix app, use your running PubSub server and handle replies in the view. To resume a conversation after the session process exits, configure persistence. [Supervised chat sessions](docs/guides/liveview-integration.md#genserver-agent-management)

### Give the agent a tool

With a tool-capable model, the agent can call your application for data. Put this module in `lib/my_app/weather.ex` or paste it into IEx. The fixed forecasts make it easy to see whether the agent actually used your data. Replace the lookup with your application's function when you're ready.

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

The answer should mention cloudy skies and 18°C. The tool count tells you whether the model called your function. Pass the returned context into the next turn so the agent can refer to the forecast.

```elixir
{:ok, follow_up} = Nous.run(agent, "Would I need a jacket there?", context: result.context)
IO.puts(follow_up.output)
```

### Define a named agent

```elixir
import Nous.DSL

trip =
  agent "Trip calculator" do
    model "openai:gpt-4o-mini"
    fallback ["ollama:qwen3"]
    instructions "Round distances to one decimal place."
    prompt "How many miles is a 42.2 km marathon?"

    tool miles(km: :number), fn km -> km * 0.621371 end
  end

{:ok, result} = Nous.run(trip)
```

Pass a task to `Nous.run/2` to override the default prompt. Use `tools [MyApp.Weather.tool()]` for existing tools or `mcp helpdesk: [:get_ticket]` for tools available through an authorized MCP connection. To keep the definition in YAML or JSON, use `Nous.load_agent!/2` with the names that file may select.

Run the [four progressive examples](examples/examples.md#named-agents) offline, or read the [agent definition and MCP guide](docs/guides/agent_definitions.md).

For user-scoped MCP tools, pass the authenticated user's `principal:` on every run, including when you resume a conversation. Nous uses that identity when discovering tools and again when invoking them.

### Stream the run into LiveView

Capture the view's PID before starting the background task. Inside the task, run the same agent with streaming enabled.

```elixir
Nous.run(agent, prompt, stream: true, notify_pid: view)
```

The view receives `{:tool_result, result}` when the tool finishes and `{:agent_delta, text}` as the model writes. The [LiveView walkthrough](docs/guides/liveview-integration.md#quick-start) includes the form, event handlers, and failure path.

### Check tool use offline

The packaged example uses a scripted model and the same Tokyo forecast. From a Mix project with Nous installed, save a baseline and compare a second run.

```bash
mix nous.eval --task Nous.Eval.Examples.Basic --k 3 --seed 1 --set-baseline weather-demo
mix nous.eval --task Nous.Eval.Examples.Basic --k 3 --seed 1 --baseline weather-demo
```

Expect five cases and 15 passing samples. The Tokyo case checks that the agent called `get_weather` with the city argument. **To see a regression**, use a checkout of Nous and follow the [editable exercise](docs/guides/evaluation.md#quick-start). Changing one tool description breaks the weather cases while the arithmetic cases still pass.

## Generate and stream text

For a single prompt, call the model directly. `generate_text` returns the completed string. `stream_text` returns an enumerable of text chunks you can write as they arrive.

```elixir
model = "openai:gpt-4o-mini"
{:ok, text} = Nous.generate_text(model, "Explain OTP supervision in one sentence.")
IO.puts(text)

{:ok, chunks} = Nous.stream_text(model, "Give an example of a supervisor restarting a worker.")
Enum.each(chunks, &IO.write/1)
```

### Return structured data

Set `output_type:` when another function needs to consume the answer. This example extracts two fields from a forecast and returns them as an Elixir map.

```elixir
extractor = Nous.new("openai:gpt-4o-mini", output_type: %{city: :string, celsius: :integer})
{:ok, %{output: forecast}} = Nous.run(extractor, "Tokyo will be cloudy today with a high of 18°C.")
forecast.celsius
# => 18
```

For an application record, use an embedded Ecto schema and add changeset validations. The guide also covers raw JSON schemas and retries after validation errors. [Structured output guide](docs/guides/structured_output.md)

## Supported Providers

Use the same model string in the text helpers, `Nous.new/2`, and the named-agent DSL.

| Where the model runs | Provider prefixes | Setup |
|---|---|---|
| Hosted APIs | `openai:`, `anthropic:`, `gemini:`, `groq:`, `mistral:`, `openrouter:`, `together:` | Configure the provider’s API key. |
| Google Vertex AI | `vertex_ai:` | Configure your Google Cloud project and credentials. [Vertex AI setup](docs/guides/vertex_ai_setup.md) |
| Local model server | `ollama:`, `lmstudio:`, `vllm:`, `sglang:` | Start the server and use its loaded model ID. Pass `base_url:` for vLLM. |
| In the BEAM process | `llamacpp:` | Load a GGUF model with the optional `llama_cpp_ex` dependency and pass its handle as `llamacpp_model:`. |
| Other OpenAI-compatible endpoints | `custom:` | Supply the endpoint’s base URL and credentials if required. [Custom providers](docs/guides/custom_providers.md) |

For example, with `qwen3` available in Ollama, `Nous.generate_text("ollama:qwen3", "Hello!")` runs locally. Set `fallback:` to an ordered list of backup models to retry eligible provider failures, such as rate limits. [Provider configuration](docs/guides/providers.md) · [Fallback chains](docs/guides/fallback.md)

## Built-in tools

Give the agent just the tools its task needs. For example, a release assistant can read the project's changelog using a workspace root supplied by the application at run time.

```elixir
reader = Nous.new("openai:gpt-4o-mini", tools: [Nous.Tools.FileRead])

{:ok, release} =
  Nous.run(reader, "Read CHANGELOG.md and summarize the latest release.",
    deps: %{workspace_root: File.cwd!()}
  )

IO.puts(release.output)
```

Add `FileGlob` to find files by pattern or `FileGrep` to search their contents. `Nous.Tools.WebFetch` fetches a web page by URL. For tools that can change the workspace, such as `Nous.Tools.FileEdit` and `Nous.Tools.Bash`, supply an approval handler. Choose a sandbox mode to confine shell subprocesses. [Tool development](docs/guides/tool_development.md) · [Permissions](docs/guides/permissions.md)

If your application uses `Nous.Tools.Bash` or `:command` hooks, also add `{:net_runner, "~> 1.4 and >= 1.4.1"}` to its dependencies.

## Memory, research, and workflows

- **Remember facts across conversations.** The memory plugin gives the agent tools to remember, recall, and forget. Start with ETS for in-memory lookup, or use SQLite or DuckDB for persistent storage and hybrid text and vector search. [Memory guide](docs/guides/memory.md)
- **Answer questions over a document collection.** The knowledge base ingests documents into linked entries the agent can query. Deep Research handles open-ended questions by searching sources and writing a report with citations. [Knowledge base](docs/guides/knowledge_base.md) · [Deep Research](docs/guides/research.md)
- **Coordinate multi-step work.** Define a workflow graph when your application controls the sequence, branches, and checkpoints. Use sub-agent delegation when a model should assign tasks, or a supervised team when agents need roles and shared state. [Workflows](docs/guides/workflows.md) · [Sub-agent example](https://github.com/nyo16/nous/blob/master/examples/13_sub_agents.exs) · [Teams](docs/guides/teams.md)

## Taking an agent into production

| When you need to… | Start here |
|---|---|
| Give tools application data or execute independent calls in parallel | [Run context and dependencies](docs/guides/context.md) · [Tool development](docs/guides/tool_development.md) |
| Let the model write a program that calls several tools in one turn | [Code Mode](docs/guides/code_mode.md) |
| Package reusable instructions or intercept a tool call | [Skills](docs/guides/skills.md) · [Hooks](docs/guides/hooks.md) |
| Require human approval or screen input and tool calls | [Permissions and approvals](docs/guides/permissions.md) · [DecisionGuard](docs/guides/decision_guard.md) |
| Route each turn to a model based on the task | [Decision models and routing](docs/guides/decision_models.md) |
| Keep a session in a supervised GenServer or cancel a run from a view | [LiveView and AgentServer](docs/guides/liveview-integration.md) |
| Tune connection pooling or use pull-based streaming backpressure | [Req and Hackney backends](docs/guides/http_backends.md) |
| Trace model requests and tool calls or export Prometheus metrics | [Observability](docs/guides/observability.md) |
| Compare a prompt or model change against a CI baseline | [Evaluation](docs/guides/evaluation.md) · [Versioned profiles and optimization](docs/guides/profiles.md) |
| Exercise a multi-turn conversation or score redacted production samples | [Simulated users](docs/guides/eval_simulation.md) · [Online evaluation](docs/guides/online_eval.md) |

For setup problems or upgrades, see [Troubleshooting](docs/guides/troubleshooting.md) and the [Migration guide](docs/guides/migration_guide.md). Browse [all guides](docs/guides/guides.md) for more.

## Run in Livebook

Open a notebook in Livebook to run it interactively. Each notebook installs Nous via `Mix.install/2`.

| Notebook | What it covers |
|---|---|
| [![Run in Livebook](https://livebook.dev/badge/v1/blue.svg)](https://livebook.dev/run?url=https%3A%2F%2Fraw.githubusercontent.com%2Fnyo16%2Fnous%2Fmaster%2Fnotebooks%2F01_intro_to_nous.livemd) [Intro to Nous](notebooks/01_intro_to_nous.livemd) | First call, first agent, streaming, reading `result.usage` |
| [![Run in Livebook](https://livebook.dev/badge/v1/blue.svg)](https://livebook.dev/run?url=https%3A%2F%2Fraw.githubusercontent.com%2Fnyo16%2Fnous%2Fmaster%2Fnotebooks%2F02_tools_and_agents.livemd) [Tools & Agents](notebooks/02_tools_and_agents.livemd) | Custom tools, permissions, an interactive approval handler |
| [![Run in Livebook](https://livebook.dev/badge/v1/blue.svg)](https://livebook.dev/run?url=https%3A%2F%2Fraw.githubusercontent.com%2Fnyo16%2Fnous%2Fmaster%2Fnotebooks%2F03_rag_knowledge_base.livemd) [RAG & Knowledge Base](notebooks/03_rag_knowledge_base.livemd) | Ingest, retrieve, and query a knowledge base with Kino inputs |

See the [examples collection](examples/examples.md) for runnable scripts and [AGENTS.md](AGENTS.md) for coding-agent integration.

## Contributing

Contributions welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) for setup,
test commands, code-quality checks, project layout, and the security
rules that apply to all code in the repo.

## License

Apache 2.0 - see [LICENSE](https://github.com/nyo16/nous/blob/master/LICENSE)

## Credits

- Inspired by [Pydantic AI](https://ai.pydantic.dev/) — Nous brings the
  same agent-shaped API to Elixir, layered on OTP for supervision and
  Phoenix for the UI story.
- HTTP: [Req](https://github.com/wojtekmach/req) + [Finch](https://github.com/sneako/finch)
