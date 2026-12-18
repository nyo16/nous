# Nous Examples

Learn Nous through practical examples, from basic usage to advanced patterns.

## Quick Start

```bash
# Run a core example
mix run examples/01_hello_world.exs

# Requires LM Studio running locally (default)
# Or set API keys for cloud providers:
export ANTHROPIC_API_KEY="sk-..."
export OPENAI_API_KEY="sk-..."
```

## Named agents

These scripts use a scripted model and execute the tools locally. Run one with
`mix run examples/agent_dsl/02_trip_calculator.exs`. Add `--live` after its
filename to use the declared provider with your credentials.

| Example | What it does |
|---|---|
| [Standup coach](https://github.com/nyo16/nous/blob/master/examples/agent_dsl/01_standup.exs) | Runs a named agent with a default prompt |
| [Trip calculator](https://github.com/nyo16/nous/blob/master/examples/agent_dsl/02_trip_calculator.exs) | Calls a typed lambda to convert kilometers to miles |
| [Changelog reviewer](https://github.com/nyo16/nous/blob/master/examples/agent_dsl/03_changelog_reviewer.exs) | Uses module tools and an ordered fallback list |
| [Support triage](https://github.com/nyo16/nous/blob/master/examples/agent_dsl/04_support_triage.exs) | Reads a ticket through MCP and recalls a scoped language preference. The [YAML](https://github.com/nyo16/nous/blob/master/examples/agent_dsl/support.yml) and [JSON](https://github.com/nyo16/nous/blob/master/examples/agent_dsl/support.json) files define the same agent. |

## Standalone APIs

Top-level entry points that don't need the full agent loop:

| File | Description |
|------|-------------|
| [llm_oneshot.exs](https://github.com/nyo16/nous/blob/master/examples/llm_oneshot.exs) | Bare `Nous.LLM` one-shot API: `generate_text/3`, `generate_text!/3`, `stream_text/3` (no agent) |
| [knowledge_base.exs](https://github.com/nyo16/nous/blob/master/examples/knowledge_base.exs) | Knowledge Base store: add entries, `search/4`, and the KB agent plugin |

## Core Examples

Progressive learning path from basics to advanced features:

| File | Description |
|------|-------------|
| [01_hello_world.exs](https://github.com/nyo16/nous/blob/master/examples/01_hello_world.exs) | Minimal example - create agent, run, get output |
| [02_with_tools.exs](https://github.com/nyo16/nous/blob/master/examples/02_with_tools.exs) | Function-based tools and context access |
| [03_streaming.exs](https://github.com/nyo16/nous/blob/master/examples/03_streaming.exs) | Real-time streaming responses |
| [04_conversation.exs](https://github.com/nyo16/nous/blob/master/examples/04_conversation.exs) | Multi-turn conversations with context continuation |
| [05_callbacks.exs](https://github.com/nyo16/nous/blob/master/examples/05_callbacks.exs) | Map callbacks and process messages (LiveView) |
| [06_prompt_templates.exs](https://github.com/nyo16/nous/blob/master/examples/06_prompt_templates.exs) | EEx templates with variable substitution |
| [07_module_tools.exs](https://github.com/nyo16/nous/blob/master/examples/07_module_tools.exs) | Tool.Behaviour pattern for module-based tools |
| [08_tool_testing.exs](https://github.com/nyo16/nous/blob/master/examples/08_tool_testing.exs) | Mock tools, spy tools, and test helpers |
| [09_agent_server.exs](https://github.com/nyo16/nous/blob/master/examples/09_agent_server.exs) | GenServer-based agent with PubSub |
| [10_react_agent.exs](https://github.com/nyo16/nous/blob/master/examples/10_react_agent.exs) | ReAct pattern for complex reasoning |
| [11_human_in_the_loop.exs](https://github.com/nyo16/nous/blob/master/examples/11_human_in_the_loop.exs) | HITL approval workflows (sync + async PubSub) |
| [12_pubsub_agent.exs](https://github.com/nyo16/nous/blob/master/examples/12_pubsub_agent.exs) | PubSub agent lifecycle, registry, persistence |
| [13_sub_agents.exs](https://github.com/nyo16/nous/blob/master/examples/13_sub_agents.exs) | Sub-agents (single + parallel) with fan-out/fan-in |
| [14_structured_output.exs](https://github.com/nyo16/nous/blob/master/examples/14_structured_output.exs) | Ecto schemas, JSON schema, multi-schema selection |
| [15_input_guard.exs](https://github.com/nyo16/nous/blob/master/examples/15_input_guard.exs) | Prompt injection detection and blocking |
| [16_hooks.exs](https://github.com/nyo16/nous/blob/master/examples/16_hooks.exs) | Lifecycle hooks: blocking, modification, priority ordering |
| [17_skills.exs](https://github.com/nyo16/nous/blob/master/examples/17_skills.exs) | Skills: modules, file-based (load from .md files/dirs), groups, matching, built-in catalog |
| [18_workflow.exs](https://github.com/nyo16/nous/blob/master/examples/18_workflow.exs) | DAG workflow engine: pipelines, branching, parallel, cycles, HITL, hooks, LLM agents |
| [19_coding_agent.exs](https://github.com/nyo16/nous/blob/master/examples/19_coding_agent.exs) | Coding agent: file/shell tools, permissions, session guardrails, transcript compaction |
| [20_sql_generation.exs](https://github.com/nyo16/nous/blob/master/examples/20_sql_generation.exs) | Text-to-SQL: `OutputSchema`-constrained queries with a SELECT-only validation tool |

## Workflow Examples

End-to-end workflows with real LLM agent steps:

| File | Description |
|------|-------------|
| [workflow/research_pipeline.exs](https://github.com/nyo16/nous/blob/master/examples/workflow/research_pipeline.exs) | Multi-agent research: plan → parallel search → synthesize report |
| [workflow/quality_loop.exs](https://github.com/nyo16/nous/blob/master/examples/workflow/quality_loop.exs) | LLM generates content, loops until quality gate passes |
| [workflow/human_review.exs](https://github.com/nyo16/nous/blob/master/examples/workflow/human_review.exs) | Human-in-the-loop: approve, edit, and suspend patterns |
| [workflow/parallel_analysis.exs](https://github.com/nyo16/nous/blob/master/examples/workflow/parallel_analysis.exs) | Batch sentiment analysis + multi-specialist parallel branches |

## Provider Examples

Provider-specific configuration and features:

| File | Description |
|------|-------------|
| [providers/anthropic.exs](https://github.com/nyo16/nous/blob/master/examples/providers/anthropic.exs) | Claude models, model settings, tools |
| [providers/openai.exs](https://github.com/nyo16/nous/blob/master/examples/providers/openai.exs) | GPT models, function calling, settings |
| [providers/lmstudio.exs](https://github.com/nyo16/nous/blob/master/examples/providers/lmstudio.exs) | Local AI with LM Studio |
| [providers/vllm_sglang.exs](https://github.com/nyo16/nous/blob/master/examples/providers/vllm_sglang.exs) | vLLM & SGLang high-performance local inference |
| [providers/vertex_ai.exs](https://github.com/nyo16/nous/blob/master/examples/providers/vertex_ai.exs) | Google Vertex AI with Goth auth |
| [providers/vertex_ai_multi_region.exs](https://github.com/nyo16/nous/blob/master/examples/providers/vertex_ai_multi_region.exs) | Vertex AI across multiple regions |
| [providers/llamacpp.exs](https://github.com/nyo16/nous/blob/master/examples/providers/llamacpp.exs) | Local NIF-based inference via llama.cpp |
| [providers/custom_providers.exs](https://github.com/nyo16/nous/blob/master/examples/providers/custom_providers.exs) | The `custom:` OpenAI-compatible provider prefix |
| [providers/switching_providers.exs](https://github.com/nyo16/nous/blob/master/examples/providers/switching_providers.exs) | Provider comparison and selection |

> The `providers/vertex_ai_goth_test.exs` and `providers/vertex_ai_integration_test.exs`
> files are manual integration smoke scripts (live credentials required), not
> tutorial examples.

## Evaluation Examples

These scripts use `{:nous_eval, "~> 0.23.0"}` and run offline with a scripted model. No API key is needed. In a checkout, run them from the Eval project:

```bash
cd packages/nous_eval
mix deps.get
mix run examples/eval/01_basic_evaluation.exs
```

The [evaluation guide](https://hexdocs.pm/nous_eval/evaluation.html#quick-start) shows how to load [examples/basic.exs](https://github.com/nyo16/nous/blob/master/packages/nous_eval/examples/basic.exs) and compare runs from the CLI.

| File | Description |
|------|-------------|
| [eval/01_basic_evaluation.exs](https://github.com/nyo16/nous/blob/master/packages/nous_eval/examples/eval/01_basic_evaluation.exs) | Task module, Elixir dataset, built-in scorers, `Nous.Eval.run/2`, console report |
| [eval/02_yaml_dataset.exs](https://github.com/nyo16/nous/blob/master/packages/nous_eval/examples/eval/02_yaml_dataset.exs) | YAML/JSONL datasets (`nous.case/1`, in `examples/eval/data/`) with scorers named in the file; markdown report |
| [eval/03_custom_scorer.exs](https://github.com/nyo16/nous/blob/master/packages/nous_eval/examples/eval/03_custom_scorer.exs) | A `Nous.Eval.Scorer` module, `Scorers.Function`, required gates vs weighted soft scorers, scorer errors |
| [eval/04_baseline_compare.exs](https://github.com/nyo16/nous/blob/master/packages/nous_eval/examples/eval/04_baseline_compare.exs) | Store runs, set a baseline label, gate a candidate with `Nous.Eval.Compare` |
| [eval/05_trace_inspection.exs](https://github.com/nyo16/nous/blob/master/packages/nous_eval/examples/eval/05_trace_inspection.exs) | Read a failing sample's trace (`Nous.Eval.Trace`) and re-score stored runs with `Nous.Eval.rescore/3` |
| [eval/06_optimize_profile.exs](https://github.com/nyo16/nous/blob/master/packages/nous_eval/examples/eval/06_optimize_profile.exs) | `Nous.Eval.Optimizer` (GEPA) turns a better tool description into an accepted `Nous.Profile`, then loads it into the agent |

## Decision Model Examples

Fully local, through `llama_cpp_ex` (needs `{:llama_cpp_ex, "~> 0.8.63"}` and GGUF files; see each script's header):

| File | Description |
|------|-------------|
| [decision_models/local_guard.exs](https://github.com/nyo16/nous/blob/master/examples/decision_models/local_guard.exs) | A local Qwen chat model guarded by `Nous.Plugins.DecisionGuard` on Clef-Flash: allow, deny, and an `on_escalate` handler |
| [decision_models/local_router.exs](https://github.com/nyo16/nous/blob/master/examples/decision_models/local_router.exs) | Clef-Flash routes each turn between a small and a large local Qwen model |

## Memory Examples

ETS is included with Nous. For SQLite or DuckDB, add `{:nous_sqlite, "~> 0.23.0"}` or `{:nous_duckdb, "~> 0.23.0"}` to your app. In a checkout, run each script from its adapter project:

```bash
(cd packages/nous_sqlite && mix deps.get && mix run ../../examples/memory/sqlite_full.exs)
(cd packages/nous_duckdb && mix deps.get && mix run ../../examples/memory/duckdb_full.exs)
```

| File | Description |
|------|-------------|
| [memory/basic_ets.exs](https://github.com/nyo16/nous/blob/master/examples/memory/basic_ets.exs) | Simplest setup — ETS store, keyword search, zero deps |
| [memory/local_bumblebee.exs](https://github.com/nyo16/nous/blob/master/examples/memory/local_bumblebee.exs) | Local semantic search via the out-of-tree Bumblebee example provider, no API keys |
| [memory/sqlite_full.exs](https://github.com/nyo16/nous/blob/master/examples/memory/sqlite_full.exs) | SQLite + FTS5, single-file production setup |
| [memory/duckdb_full.exs](https://github.com/nyo16/nous/blob/master/examples/memory/duckdb_full.exs) | DuckDB with ILIKE text search + cosine-similarity vector scan |
| [memory/postgresql_full.exs](https://github.com/nyo16/nous/blob/master/examples/memory/postgresql_full.exs) | PostgreSQL + tsvector + pgvector, full Store implementation |
| [memory/cross_agent.exs](https://github.com/nyo16/nous/blob/master/examples/memory/cross_agent.exs) | Two agents sharing memory with scoping |
| [memory/auto_update.exs](https://github.com/nyo16/nous/blob/master/examples/memory/auto_update.exs) | Auto-update memory after each run (no explicit tool calls) |

## Advanced Examples

Production patterns and advanced features:

| File | Description |
|------|-------------|
| [advanced/context_updates.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/context_updates.exs) | Tool context updates and state management |
| [advanced/error_handling.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/error_handling.exs) | Manual retries and error handling |
| [advanced/fallback.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/fallback.exs) | Built-in provider/model failover chains |
| [advanced/teams.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/teams.exs) | Multi-agent team lifecycle: roles, shared state, comms |
| [advanced/decisions.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/decisions.exs) | Decision-graph tracking (core API + agent plugin) |
| [advanced/deep_research.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/deep_research.exs) | Autonomous deep research with citations |
| [advanced/summarization.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/summarization.exs) | Auto-compact long conversation history via the Summarization plugin |
| [advanced/web_tools.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/web_tools.exs) | Web/search tools: WebFetch, SearchScrape, Tavily, Brave |
| [advanced/telemetry.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/telemetry.exs) | Custom metrics and cost tracking |
| [advanced/cancellation.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/cancellation.exs) | Task and streaming cancellation |
| [advanced/liveview_integration.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/liveview_integration.exs) | LiveView **patterns reference** — 6 patterns (non-streaming, streaming, tools, cancellation, AgentServer, map-callbacks) |
| [advanced/liveview_chat.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/liveview_chat.exs) | A **complete chat app** — one ChatLive module: streaming, tools, sessions, auto-scroll |
| [advanced/liveview_multi_agent.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/liveview_multi_agent.exs) | A **multi-agent dashboard** — real-time PubSub status across agents |
| [advanced/tool_permissions.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/tool_permissions.exs) | Permission policies: presets, custom deny/approve, tool filtering |
| [advanced/distributed_agents.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/distributed_agents.exs) | **BEAM differentiator** — agents across two nodes, one killed mid-run, supervisor restart, persisted context recovered |
| [advanced/rag_documents.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/rag_documents.exs) | End-to-end RAG over this repo's own `docs/`: glob → chunk → KnowledgeBase → cited answers |
| [advanced/cost_aware_routing.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/cost_aware_routing.exs) | Per-request model routing from live `Nous.Usage` cost data and telemetry, with `fallback:` |
| [advanced/streaming_backpressure.exs](https://github.com/nyo16/nous/blob/master/examples/advanced/streaming_backpressure.exs) | Measure the Req/Finch 8 MiB in-flight window with a slow consumer and a local SSE server |

## Running Examples

Most examples use LM Studio by default (free, local):

1. Download [LM Studio](https://lmstudio.ai/)
2. Load a model (e.g., Qwen)
3. Start the local server
4. Run: `mix run examples/01_hello_world.exs`

For cloud providers, set the appropriate API key:
```bash
ANTHROPIC_API_KEY="..." mix run examples/providers/anthropic.exs
OPENAI_API_KEY="..." mix run examples/providers/openai.exs
```
