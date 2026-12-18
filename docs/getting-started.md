# Getting Started with Nous

This guide picks up where the [README Quick Start](../README.md#quick-start)
leaves off. It assumes you already have Nous installed (`{:nous, "~> 0.22.0"}`)
and a provider configured (API key set, or a local LM Studio / Ollama / vLLM
server running).

It covers four real-world building blocks:

1. [Building your first multi-tool agent](#building-your-first-multi-tool-agent)
2. [Handling errors in production](#handling-errors-in-production)
3. [Persisting agent state](#persisting-agent-state)
4. [Wiring up callbacks for observability](#wiring-up-callbacks-for-observability)

Plus two reference patterns at the end:

- [Error handling](#error-handling)
- [Conversation state as a GenServer](#conversation-state-as-a-genserver)

## Building your first multi-tool agent

Start with `MyApp.Weather` from the [first tool walkthrough](../README.md#2-give-an-agent-a-tool). Add a second named tool with an explicit schema. A model sees the tool name, description, and parameters when deciding which function to call.

```elixir
list_cities =
  Nous.Tool.from_function(fn _ctx, _args -> ["Paris", "Oslo", "Tokyo"] end,
    name: "list_cities",
    description: "List cities with an available forecast",
    parameters: %{"type" => "object", "properties" => %{}, "required" => []}
  )

agent = Nous.new("openai:gpt-4o-mini", tools: [MyApp.Weather.tool(), list_cities])
{:ok, result} = Nous.run(agent, "Which cities have forecasts? Check the last city's weather.")
IO.puts(result.output)
```

Nous executes tool calls sequentially by default and gives their results back to the model. For independent calls in one model response, you can [enable parallel tool execution](guides/tool_development.md#parallel-tool-calls).

For a working version of this pattern see
[`examples/02_with_tools.exs`](https://github.com/nyo16/nous/blob/master/examples/02_with_tools.exs) and
[`examples/07_module_tools.exs`](https://github.com/nyo16/nous/blob/master/examples/07_module_tools.exs).

### Give the agent a name and a default task

The named-agent DSL lets you keep the agent's name, model, tools and default task together. This example reuses the weather tool from the walkthrough.

```elixir
import Nous.DSL

forecast =
  agent "Morning forecast" do
    model "openai:gpt-4o-mini"
    tools [MyApp.Weather.tool()]
    instructions "Report the temperature in Celsius."
    prompt "What's the weather in Oslo?"
  end

{:ok, oslo} = Nous.run(forecast)
{:ok, tokyo} = Nous.run(forecast, "What's the weather in Tokyo?")
```

To try the DSL without a provider account, run `mix run examples/agent_dsl/02_trip_calculator.exs` from the repository root. The [named agent guide](guides/agent_definitions.md) also shows how to load a definition from YAML or JSON and connect tools that require authentication.

## Handling errors in production

`Nous.run/3` returns `{:ok, result}` or `{:error, reason}`. In production you
typically want three things on top of that: retries on transient errors,
provider fallback, and structured logging.

### Provider fallback

```elixir
agent =
  Nous.new("openai:gpt-4o",
    fallback: ["anthropic:claude-sonnet-4-5-20250929", "groq:llama-3.3-70b-versatile"]
  )

{:ok, result} = Nous.run(agent, "Hello")
```

Fallback triggers on `Nous.Errors.ProviderError` and `Nous.Errors.ModelError`
only — application errors (validation, max iterations, tool errors) return
immediately because a different model wouldn't help.

### Retries on transient errors

```elixir
defmodule Retry do
  def with_backoff(fun, attempts \\ 3, base \\ 200)
  def with_backoff(_fun, 0, _base), do: {:error, :exhausted}

  def with_backoff(fun, attempts, base) do
    case fun.() do
      {:ok, _} = ok -> ok
      {:error, %Nous.Errors.ProviderError{}} ->
        Process.sleep(base)
        with_backoff(fun, attempts - 1, base * 2)
      {:error, _} = err -> err
    end
  end
end

Retry.with_backoff(fn -> Nous.run(agent, "Hello") end)
```

Working version: [`examples/advanced/error_handling.exs`](https://github.com/nyo16/nous/blob/master/examples/advanced/error_handling.exs).

## Persisting agent state

For agents that live longer than a single request — chatbots, long-running
research jobs, anything user-facing — wire them through
`Nous.AgentDynamicSupervisor` with a persistence backend. See [Supervised sessions](guides/sessions.md).

The [persistence example](https://github.com/nyo16/nous/blob/master/examples/12_pubsub_agent.exs) shows how to start a session and save its context. The built-in ETS persistence backend survives an agent process restart within the same running node. For longer-lived storage, implement `Nous.Persistence`.

## Wiring up callbacks for observability

Callbacks fire at well-known points in the agent loop. Use them for token
streaming to a UI, structured logging, metrics, or to bridge into PubSub.

```elixir
{:ok, result} =
  Nous.run(agent, "Summarize the latest news on Elixir.",
    stream: true,
    callbacks: %{
      on_llm_new_delta:        fn _event, delta -> IO.write(delta) end,
      on_llm_new_thinking_delta: fn _event, t -> IO.write(["[think] ", t]) end,
      on_tool_call:            fn _event, call -> Logger.info("tool: #{call.name}") end,
      on_tool_response:        fn _event, resp -> Logger.info("result: #{inspect(resp)}") end
    }
  )
```

Use `Nous.stream_text/3` for plain text chunks. `Nous.run_stream/3` exposes model events without executing tools. For a complete streamed agent loop, use `Nous.run/3` with `stream: true`. The [LiveView walkthrough](guides/liveview-integration.md#quick-start) sends those events to the view with `notify_pid:`.

For metrics, attach to the built-in telemetry events:

```elixir
Nous.Telemetry.attach_default_handler()
```

See [`examples/advanced/telemetry.exs`](https://github.com/nyo16/nous/blob/master/examples/advanced/telemetry.exs).

## Common Patterns

### Error Handling

```elixir
case Nous.run(agent, prompt) do
  {:ok, result} ->
    IO.puts("Success: #{result.output}")
  {:error, reason} ->
    IO.puts("Error: #{inspect(reason)}")
end
```

### Conversation State as a GenServer

When you want a process-local chat session with full conversation history:

```elixir
defmodule ChatBot do
  use GenServer

  def start_link(model) do
    GenServer.start_link(__MODULE__, model)
  end

  def ask(pid, question) do
    GenServer.call(pid, {:ask, question})
  end

  def init(model) do
    agent = Nous.new(model)
    {:ok, %{agent: agent, messages: []}}
  end

  def handle_call({:ask, question}, _from, state) do
    # History is a list of %Nous.Message{} structs (not bare maps).
    messages = state.messages ++ [Nous.Message.user(question)]

    # Pass the history under the :messages key — a bare list is not valid input.
    {:ok, result} = Nous.run(state.agent, messages: messages)

    # Update conversation history
    new_messages = messages ++ [Nous.Message.assistant(result.output)]

    {:reply, result.output, %{state | messages: new_messages}}
  end
end
```

For the built-in server, see [Supervised sessions](guides/sessions.md) and
[`examples/09_agent_server.exs`](https://github.com/nyo16/nous/blob/master/examples/09_agent_server.exs).

## What's Next?

- **More examples** → [`examples/`](../examples/examples.md) (the numbered
  walkthroughs, plus `providers/`, `memory/`, `advanced/`, `workflow/`, `eval/`)
- **Specific features** → [the guides index](guides/guides.md) — tool development,
  structured output, hooks, skills, memory, workflows, knowledge base,
  LiveView integration, evaluation
- **Production deployment** → [Best Practices](guides/best_practices.md)
- **Troubleshooting** → [Troubleshooting Guide](guides/troubleshooting.md)
