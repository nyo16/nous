# Nous guides

Start with a tool call, stream the run into a view, then check its behavior offline. Use the guides below as your application grows.

## Start here

- **[Getting Started](../getting-started.md)** — install, first agent, tools, streaming, persistence.
- **[Phoenix LiveView Integration](liveview-integration.md)** — real-time streaming, multi-user coordination, production patterns.
- **[Evaluation](https://hexdocs.pm/nous_eval/evaluation.html)** — eval task modules, datasets, scorers and LLM judges, traces, statistics, baselines and a CI regression gate.

## Run an agent in production

- [Named agents and MCP tools](agent_definitions.md) covers DSL and file definitions, authenticated runs and scoped memory.

- **[Tool Development](tool_development.md)** — schema validation, timeouts, [parallel tool calls](tool_development.md#parallel-tool-calls), and testing.
- **[Context & Dependencies](context.md)** — passing `deps` to tools/prompts and the run context.
- **[Structured Output](structured_output.md)** — typed/validated results via Ecto schemas, schemaless types, or raw JSON schema.
- **[Permissions & Guardrails](permissions.md)** — tool permission policies, human approval, and [input guards](permissions.md#input-guard-fail-closed).
- **[Observability & Telemetry](observability.md)** — telemetry events, default handler, and Prometheus via PromEx.
- **[Supervised sessions](sessions.md)** — start an agent by ID, queue or interrupt turns, subscribe to results, and restore a saved conversation.
- **[Transcripts](transcript.md)** — conversation history: measuring, compacting, rendering, and exporting message lists.
- **[Production Best Practices](best_practices.md)** — architecture, security, scaling, monitoring.
- **[Troubleshooting](troubleshooting.md)** — common development and deployment issues.
- **[Migration Guide](migration_guide.md)** — version upgrades and breaking changes.

## Extend an agent

- **Plugins** — implement `Nous.Plugin` to add reusable behavior to the agent loop. See the [human-in-the-loop example](https://github.com/nyo16/nous/blob/master/examples/11_human_in_the_loop.exs).
- **[Memory](memory.md)** — persistent, searchable agent memory (keyword + vector, decay, scoping).
- **[Hooks](hooks.md)** — lifecycle interceptors to block, modify, or audit agent actions.
- **[Skills](skills.md)** — reusable instruction/capability packages (module- and file-based) and the built-in catalog.
- **[Code Mode](code_mode.md)** — the model writes a program that calls tools: one round trip instead of a chain.
- **[Workflow Engine](workflows.md)** — DAG/graph-based orchestration of agents, tools, and control flow.
- **[Sub-agent delegation](https://github.com/nyo16/nous/blob/master/examples/13_sub_agents.exs)** — let a parent agent delegate a task or spawn several agents.
- **[Multi-Agent Teams](teams.md)** — supervised agent groups, roles, shared state, comms, and rate limiting.
- **[Decision Graph](decisions.md)** — track goals, decisions, and outcomes as a graph.
- **[Deep Research](research.md)** — autonomous multi-step research with citations (`Nous.Research.run/2`).
- **[Knowledge Base](knowledge_base.md)** — an LLM-compiled wiki for ingesting documents and querying linked entries.

## Advanced evaluation

- **[Guard calibration](decision_guard.md#calibration)** — check decisions against labeled inputs and review proposed thresholds.
- **[Profiles & Optimization](https://hexdocs.pm/nous_eval/profiles.html)** — versioned prompt and tool-description text (`Nous.Profile`), CI checks, and the GEPA/OPRO optimizer that proposes reviewed profiles.
- **[Simulated Users](https://hexdocs.pm/nous_eval/eval_simulation.html)** — multi-turn evals with an LLM-simulated user, end-state scoring, pass^k and adversarial breach@k.
- **[Online Evaluation](https://hexdocs.pm/nous_eval/online_eval.html)** — opt-in sampling of production runs with mandatory redaction, retention and budgets, and promotion into datasets.

## Providers and backends

- **[Providers Overview](providers.md)** — all 13 providers + `custom:`, and how to switch with one string.
- **[Custom Providers](custom_providers.md)** — the `custom:` OpenAI-compatible prefix.
- **[HTTP Backends](http_backends.md)** — Req/Finch, custom backends and streaming backpressure.
- **[Vertex AI Setup](vertex_ai_setup.md)** — Google Cloud Vertex AI configuration.
- **[Fallback Chains](fallback.md)** — automatic provider/model failover.
- **[Decision Models](decision_models.md)** — non-generative classifiers (Clef, Clef-Flash, Jev): backends, local llama_cpp_ex setup, latency, decision hooks and per-turn model routing.
- **[DecisionGuard](decision_guard.md)** — decision-model security guard for user input, tool calls, tool results and model output: presets, latency, canary, sub-agent inheritance.

For working code, see the [examples collection](../../examples/examples.md).
