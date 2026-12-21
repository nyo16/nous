# Migration Guide

Version-to-version upgrade notes for Nous. One section per release boundary,
oldest first. Every entry here was checked against the code that shipped it —
`CHANGELOG.md` is the full record, this guide is only the part that requires you
to change something.

## Version compatibility

| | |
|---|---|
| Current version | `0.27.0` |
| Elixir | `~> 1.18` |

```elixir
defp deps do
  [{:nous, "~> 0.27.0"}]
end
```

Boundaries are cumulative: if you are skipping versions, read every section
between your current version and your target in order. **0.16.1** and
**0.18.0** are formally breaking, and **0.17.1** / **0.17.2** shipped breaking
removals and renames despite their patch numbers. **0.16.3**, **0.16.5**,
**0.17.2**, **0.18.2**, **0.18.3** and **0.19.1** tighten security defaults,
which can change the behaviour of a working setup — those are called out
inline.

## Contents

- [0.15.x to 0.16.0](#015x-to-0160) — Gemini/Vertex request surface
- [0.16.0 to 0.16.1](#0160-to-0161) — **breaking**: provider error contract, Goth precedence
- [0.16.1 to 0.16.2](#0161-to-0162) — four deprecations, AgentServer PubSub topic
- [0.16.2 to 0.16.5](#0162-to-0165) — approval-gate and InputGuard defaults
- [0.16.5 to 0.17.0](#0165-to-0170) — `parallel_tool_calls`, AgentRunner split
- [0.17.0 to 0.17.3](#0170-to-0173) — **breaking**: dead memory stores removed, guard modules renamed, `net_runner` optional, sub-agent and LLMJudge defaults
- [0.17.3 to 0.18.0](#0173-to-0180) — **breaking**: hook semantics, `:post_response` blocking, dependency floors
- [0.18.1 to 0.18.2](#0181-to-0182) — security defaults: InputGuard blocks on detector failure, Teams roles and skill `allowed_tools` enforced, scoped KB/memory access, dependency floors
- [0.18.2 to 0.18.3](#0182-to-0183) — InputGuard checks every unanswered message and text attachments
- [0.18.3 to 0.19.0](#0183-to-0190) — `llamacpp:` tool calling and `llama_cpp_ex ~> 0.8.63`, agent `max_iterations`
- [0.19.0 to 0.19.1](#0190-to-0191) — plugins initialise on every entry point, memory `:namespace` scoping, KB health-check scoping
- [0.19.2 to 0.19.3](#0192-to-0193) — per-run `max_iterations`, `messages:` sends the system prompt, `seed` forwarded
- [0.19.3 to 0.20.0](#0193-to-0200) — **breaking**: old `Nous.Eval` removed, plugin `before_run/2`, `new_messages` per run, telemetry keys, profiles, store dependency bumps
- [0.20.1 to 0.21.0](#upgrading-scoped-conversations) — authenticated conversation snapshots
- [0.21.2 to 0.22.0](#0212-to-0220) — **breaking**: HTTP backends, agent options, provider keys, MCP and checkpoints
- [0.22.0 or 0.23.0 to 0.24.0](#0220-or-0230-to-0240) — one package, optional database drivers
- [0.24.0 to 0.25.0](#0240-to-0250) — native Nous UI monitoring
- [0.25.0 to 0.26.0](#0250-to-0260) — MCP client replacement
- [0.26.0 to 0.27.0](#0260-to-0270) — **breaking**: decision scores, validation and Workers AI budgets
- [Related guides](#related-guides)

## 0.15.x to 0.16.0

Additive. Nothing to change; a large new request surface for `gemini:` and
`vertex_ai:` becomes available, plus one timeout default worth knowing about.

### New Gemini / Vertex settings

These are `model_settings` (or `default_settings`) keys. They are read by
`Nous.Messages.Gemini` and wired through `build_request_params/3` on both
`Nous.Providers.Gemini` and `Nous.Providers.VertexAI`, so the same key works
against either entry point.

| Setting | Lands in the request as | Notes |
|---------|-------------------------|-------|
| `:thinking_config` | `generationConfig.thinkingConfig` | Accepts `%{thinking_budget: 1024, include_thoughts: true}` or the native `%{"thinkingBudget" => 1024, "includeThoughts" => true}` |
| `:json_response` | `generationConfig.responseMimeType` | `true` forces JSON with no schema |
| `:json_schema` | `generationConfig.responseSchema` | Also forces the JSON mime type |
| `:response_format` | both of the above | Cross-provider shape: `%{type: :json_schema, schema: schema}` or `%{type: :json_object}` |
| `:safety_settings` | top-level `safetySettings` | Atom-keyed entries are stringified for you |
| `:tool_config` | top-level `toolConfig` | Raw map, passed through |
| `:tool_choice` | top-level `toolConfig` | Friendly form: `:auto`, `:any`, `:required`, `:none`, `{:any, ["fn_a"]}` |
| `:native_tools` | extra entries in `tools` | `:google_search`, `:url_context`, `:code_execution`, `{tool, config}` tuples, or raw maps |
| `:cached_content` | top-level `cachedContent` | Pass-through; create the cache via the Vertex REST API |
| `:top_k` | `generationConfig.topK` | |
| `:seed` | `generationConfig.seed` | |
| `:candidate_count` | `generationConfig.candidateCount` | |
| `:presence_penalty` | `generationConfig.presencePenalty` | |
| `:frequency_penalty` | `generationConfig.frequencyPenalty` | |
| `:response_modalities` | `generationConfig.responseModalities` | |

`:tool_config` and `:tool_choice` write the same field, and the raw map wins:
the resolver is `settings[:tool_config] || normalize_tool_choice(settings[:tool_choice])`.
Set one or the other, not both.

```elixir
agent =
  Nous.new("vertex_ai:gemini-3.1-pro-preview",
    instructions: "Answer with citations.",
    model_settings: %{
      thinking_config: %{thinking_budget: 1024, include_thoughts: true},
      native_tools: [:google_search],
      tool_choice: :auto,
      safety_settings: [%{category: "HARM_CATEGORY_HARASSMENT", threshold: "BLOCK_ONLY_HIGH"}]
    }
  )

{:ok, result} = Nous.run(agent, "What shipped in Elixir 1.18?")
```

### Function calling on Gemini/Vertex now works

Before 0.16.0 the high-level `Nous.LLM` path silently dropped `:tools` for
`gemini:` and `vertex_ai:`. Declarations are now serialized into Vertex's
`tools[].functionDeclarations` shape via `Nous.ToolSchema.to_gemini/1`, which
strips OpenAI's `strict` field and unsupported `additionalProperties` from the
parameter schema.

If you worked around the gap by hand-building requests against the Vertex REST
API, you can move back to the normal `:tools` option. Tool calls also survive a
thinking loop now: `thoughtSignature` is preserved on parsed tool calls under
`tool_call["metadata"]["thought_signature"]` and echoed back on the next
assistant turn, including on `{:tool_call_delta, ...}` stream events.

`Nous.LLM.stream_text/3` honours `:tools` as of this release: tool-call deltas
are aggregated per turn, tools execute between turns, and text deltas keep
flowing to the caller as they are produced.

### Streaming timeouts now come from `receive_timeout`

The separate streaming-timeout constants inside `Nous.Providers.VertexAI` (300s)
and `Nous.Providers.Gemini` (120s) were removed. Streaming and non-streaming
both use `model.receive_timeout`, which for every cloud provider defaults to
`180_000` ms.

That is a **shorter** ceiling than the old Vertex streaming path and a **longer**
one than the old Gemini streaming path. If you depended on either, set it
explicitly:

```elixir
agent = Nous.new("vertex_ai:gemini-3.1-pro-preview", receive_timeout: 300_000)
```

## 0.16.0 to 0.16.1

Two breaking changes. Both are about how a misconfiguration surfaces.

### Provider config errors return a tuple instead of raising

`Nous.Providers.LMStudio`, `Nous.Providers.SGLang`, `Nous.Providers.VLLM` and
`Nous.Providers.Custom` return `{:error, {:invalid_config, reason}}` where they
previously raised `ArgumentError`. `Nous.Providers.LlamaCpp` returns
`{:error, %Nous.Errors.ProviderError{}}` where it previously raised, when the
`:llamacpp_model` option is missing.

```elixir
# Before 0.16.1
try do
  Nous.Providers.LMStudio.chat(params)
rescue
  ArgumentError -> {:error, :bad_config}
end

# 0.16.1+
case Nous.Providers.LMStudio.chat(params) do
  {:ok, response} -> {:ok, response}
  {:error, {:invalid_config, reason}} -> {:error, {:bad_config, reason}}
  {:error, reason} -> {:error, reason}
end
```

```elixir
# 0.16.1+ — llamacpp with no :llamacpp_model
{:error, %Nous.Errors.ProviderError{details: :missing_llamacpp_model}} =
  Nous.Providers.LlamaCpp.chat(params)
```

Where the error actually fires depends on the provider's base-URL mode:

- `custom:` requires a base URL. It is resolved from the `:base_url` option,
  then `CUSTOM_BASE_URL`, then `config :nous, :custom, base_url: "..."`. If all
  three are empty you get `{:error, {:invalid_config, reason}}`.
- `lmstudio:`, `vllm:` and `sglang:` resolve `:base_url`, then
  `LMSTUDIO_BASE_URL` / `VLLM_BASE_URL` / `SGLANG_BASE_URL`, then the provider's
  built-in localhost default — so they only fail when the URL you supplied is
  rejected by `Nous.UrlGuard.validate/2` (bad scheme, unresolvable host,
  SSRF-blocked target).

Per-provider settings live under a provider key, not in a `providers:` map:

```elixir
config :nous, :custom,
  base_url: "http://localhost:8080/v1",
  allow_private_hosts: true
```

Cloud API keys are flat top-level keys read by `Nous.Model`:

```elixir
config :nous,
  openai_api_key: System.get_env("OPENAI_API_KEY"),
  anthropic_api_key: System.get_env("ANTHROPIC_API_KEY"),
  google_ai_api_key: System.get_env("GOOGLE_AI_API_KEY")
```

The high-level entry points — `Nous.run/3`, `Nous.generate_text/3`,
`Nous.Agent.run/3` — already returned result tuples and are unaffected.

One raise survives on purpose and is *not* part of this change:
`Nous.Model.parse/2` still raises `ArgumentError` for `"custom:<model>"` when no
base URL can be resolved, because that happens while you are building the model
struct rather than while dispatching a request. `Nous.new("custom:my-model")`
with nothing configured therefore raises; the tuple contract above governs the
provider call.

### Vertex AI prefers Goth over `VERTEX_AI_ACCESS_TOKEN`

Credential precedence in `Nous.Providers.VertexAI` is now:

1. `:api_key` passed in options — explicit always wins.
2. A configured Goth instance (`:goth` in options or
   `config :nous, :vertex_ai, goth: MyApp.Goth`) — used **exclusively**.
3. `VERTEX_AI_ACCESS_TOKEN` / `config :nous, :vertex_ai, api_key: "..."`.

Previously a Goth failure fell through to step 3, so a stale or missing env var
produced a confusing 401 instead of the real cause. A Goth failure now surfaces
directly:

```elixir
# 0.16.1+
{:error, %{reason: :goth_error, message: _, details: _}} = Nous.run(agent, "hi")

# Goth configured but the dependency is not compiled in
{:error, %{reason: :goth_not_available}} = Nous.run(agent, "hi")
```

If you configured both a Goth instance and `VERTEX_AI_ACCESS_TOKEN` and relied
on the env var as a fallback, pick one. To keep using the env var, drop the
`:goth` configuration:

```elixir
# Before — Goth configured, env var used as a silent fallback
config :nous, :vertex_ai, goth: MyApp.Goth

# After — env-var-only: remove the :goth key entirely
config :nous, :vertex_ai, []
```

See [Vertex AI setup](vertex_ai_setup.md) for the service-account path.

## 0.16.1 to 0.16.2

Four deprecations, one topic change with no compatibility shim, and several
struct/return-shape additions.

### Deprecated functions

All six functions below still exist in 0.17.0 and still behave as they always
did. Each carries `@deprecated`, so calling one produces a compile-time warning
in your project. They are thin wrappers with no logic of their own — migrating
is a mechanical rename, and doing it now is what stops the warning.

| Deprecated | Replacement |
|------------|-------------|
| `Nous.ToolSchema.to_openai/1` | `Nous.Tool.to_openai_schema/1` |
| `Nous.Agent.tool/3` | `Nous.Agent.new/2` with `:tools`, or a `%Nous.Tool{}` |
| `Nous.Eval.run!` | `Nous.Eval.run` on a suite (the suite API was removed in 0.20.0, see [0.19.3 to 0.20.0](#0193-to-0200)) |
| `Nous.Decisions.path_between/4` | `store_mod.query(state, :path_between, from_id: ..., to_id: ...)` |
| `Nous.Decisions.descendants/3` | `store_mod.query(state, :descendants, node_id: ...)` |
| `Nous.Decisions.ancestors/3` | `store_mod.query(state, :ancestors, node_id: ...)` |

```elixir
# Deprecated:
schema = Nous.ToolSchema.to_openai(tool)

# Preferred:
schema = Nous.Tool.to_openai_schema(tool)
```

`Nous.Agent.tool/3` prepended one tool at a time to an existing agent. Build the
list up front instead — `Nous.Agent.new/2` accepts function references, `%Nous.Tool{}`
structs, and `Nous.Tool.Behaviour` modules in the same list.

```elixir
# Deprecated:
agent =
  "openai:gpt-4o"
  |> Nous.Agent.new(instructions: "Be concise")
  |> Nous.Agent.tool(&MyTools.search/2)
  |> Nous.Agent.tool(&MyTools.calculate/2)

# Preferred:
agent =
  Nous.Agent.new("openai:gpt-4o",
    instructions: "Be concise",
    tools: [&MyTools.search/2, &MyTools.calculate/2]
  )
```

The old `Nous.Eval.run!` raised on failure; `Nous.Eval.run` returned the
tuple the rest of the library uses. Both took a suite, an API removed in
0.20.0 (`run!` with it); see [0.19.3 to 0.20.0](#0193-to-0200) for the
task-module replacement.

The three graph-traversal helpers delegate straight to the store's `query/3`.
Call the store yourself — it is one fewer indirection and the same result.

```elixir
# Deprecated:
{:ok, path} = Nous.Decisions.path_between(Nous.Decisions.Store.ETS, state, from_id, to_id)

# Preferred:
{:ok, path} =
  Nous.Decisions.Store.ETS.query(state, :path_between, from_id: from_id, to_id: to_id)
```

`active_goals/2` and `recent_decisions/3` on `Nous.Decisions` are **not**
deprecated. See [Decision Graph](decisions.md) for the full query list.

### AgentServer publishes on `"nous:agent:<id>"`

`Nous.AgentServer` used to subscribe to a bare `"agent:#{session_id}"` while
`Nous.PubSub.agent_topic/1` already returned `"nous:agent:#{session_id}"` — so
anything publishing through the helper never reached the server. As of 0.16.2
the server subscribes and broadcasts on the helper's topic.

There is no backward-compatible alias. The bare `"agent:<id>"` topic is neither
published to nor subscribed by any part of Nous. Any hardcoded topic string in
your app must be replaced:

```elixir
# Before 0.16.2 — no longer matches anything
Phoenix.PubSub.subscribe(MyApp.PubSub, "agent:#{session_id}")

# 0.16.2+ — always build the topic with the helper
Phoenix.PubSub.subscribe(MyApp.PubSub, Nous.PubSub.agent_topic(session_id))
```

Use the helper rather than the literal string; the prefix is an implementation
detail. See [LiveView integration](liveview-integration.md) for the full
subscribe/handle_info pattern.

### Shape changes to check

- **`%Nous.Usage{}` gained two fields**: `cache_creation_input_tokens` and
  `cache_read_input_tokens`, both defaulting to `0` and summed by
  `Nous.Usage.add/2`. Anthropic and Gemini now populate them, and both providers
  also set `requests: 1` where they previously left it at `0`. Code that
  pattern-matches the struct exhaustively, or that aggregates usage by hand,
  needs updating.
- **`Nous.Messages.OpenAI.decode_arguments/1` returns a tuple**:
  `{:ok, map()} | {:error, {:invalid_json, raw}}` instead of a bare map. Malformed
  tool-call JSON is now tagged and short-circuited into a tool error the model
  can retry against, rather than handed to your tool as bogus arguments.
- **`Nous.Message.tool/3` accepts `:name`**, which threads the original
  `functionCall.name` through. This is required for Gemini/Vertex tool
  roundtrips; if you construct tool-result messages by hand for those providers,
  pass it.

  ```elixir
  Nous.Message.tool(tool_call_id, "Search results: ...", name: "search")
  ```

- **`Nous.Hook` gained `fail_closed`** (default `false`). On a blocking event
  (`:pre_tool_use`, `:pre_request`), a hook that raises or times out currently
  fails open. Opt security-gating hooks into denying instead:

  ```elixir
  hook = Nous.Hook.new(:pre_tool_use, handler: &MyApp.Guard.check/2, fail_closed: true)
  ```

- **Telemetry events were reconciled.** `[:nous, :agent, :iteration, :start]`,
  `[:nous, :agent, :iteration, :stop]`, `[:nous, :context, :update]` and
  `[:nous, :callback, :execute]` are documented *and* emitted now. Conversely
  `[:nous, :provider, :stream, :chunk]` was never reachable and has been removed
  — detach any handler attached to it. See [Observability](observability.md).

## 0.16.2 to 0.16.5

0.16.3 and 0.16.4 are security and hardening releases; 0.16.5 changes two
security defaults. Two of the three items below can make a previously-working
agent start asking for approval, so read them before upgrading an unattended
deployment.

### 0.16.3: module-registered tools honour `requires_approval`

`Nous.Tool.from_module/2` hardcoded `requires_approval: false` instead of
reading it from the tool's metadata, so `Nous.Tools.Bash`, `Nous.Tools.FileWrite`
and `Nous.Tools.FileEdit` registered through the standard path ran with **no**
human-approval gate. It now falls back to the module's metadata the same way
`name`, `description` and `parameters` already did.

No code change is required, but the gate that was silently absent is now active:
make sure an approval handler is wired up, or those tool calls will be denied.
See [Permissions](permissions.md).

### 0.16.5: InputGuard fails closed on dropped strategies

**Behaviour change.** Under the default `aggregation: :any`, a detection
strategy that errored or timed out used to be silently dropped — and if it was
the only real detector, flagged input passed as `:safe`. A dropped strategy now
upgrades an otherwise-`:safe` verdict to `:suspicious`.

The new `:fail_closed` option controls this. It defaults to `true` for
`aggregation: :any` (where a single surviving detector decides the outcome) and
`false` for `:majority` / `:all`, which already count drops against the
configured denominator. Drops emit a `Logger` warning and a
`[:nous, :input_guard, :strategy_dropped]` telemetry event.

A new `:strategy_timeout` option (default `30_000` ms) bounds the parallel,
non-short-circuit path; a strategy exceeding it is killed and counts as a drop.

An `:any` guard with a flaky strategy may now warn or block where it previously
passed. To restore the old behaviour, opt out explicitly:

```elixir
agent = Nous.new("openai:gpt-4o", plugins: [Nous.Plugins.InputGuard])

{:ok, result} =
  Nous.run(agent, user_input,
    deps: %{
      input_guard_config: %{
        strategies: [{Nous.Plugins.InputGuard.Strategies.Pattern, []}],
        aggregation: :any,
        fail_closed: false,
        strategy_timeout: 30_000
      }
    }
  )
```

The better fix is usually to find out why the strategy is being dropped — the
telemetry event and log line carry the count.

### 0.16.5: `:permissive` no longer auto-approves execute-class tools

**Behaviour change.** `Nous.Permissions.requires_approval?/3` is category-aware
and keeps the approval gate on `category: :execute` tools even under
`:permissive` mode. The two-argument `requires_approval?/2` is unchanged and
still returns `false` for every tool under `:permissive`.

Built-in `Nous.Tools.Bash` was already self-gated via its own
`requires_approval: true`, so this closes the gap for **custom** execute-class
tools that relied on the policy for their gate.

```elixir
# Before 0.16.5 — :permissive dropped the gate on everything
policy = Nous.Permissions.build_policy(mode: :permissive)

# 0.16.5+ — unattended shell execution must be requested explicitly
policy = Nous.Permissions.build_policy(mode: :permissive, allow_unattended_execute: true)
```

`allow_unattended_execute` defaults to `false`, so a single `:permissive` switch
can no longer turn an LLM into unattended remote code execution.

0.16.5 also fixed a bypass where a `pre_tool_use` hook returning `{:modify, ...}`
skipped policy approval. No action needed — the modify branch now applies the
same gate as the allow branch.

## 0.16.5 to 0.17.0

One opt-in feature, one internal reorganisation, and three fixes that change
what you observe.

### `parallel_tool_calls`

`%Nous.Agent{}` gains `:parallel_tool_calls`, default `false`. When a single
model response contains multiple tool calls, approved executions fan out under
`Nous.TaskSupervisor`.

```elixir
agent =
  Nous.new("openai:gpt-4o",
    tools: [&MyTools.fetch_user/2, &MyTools.fetch_orders/2],
    parallel_tool_calls: true
  )
```

What stays sequential, in original call order:

- `pre_tool_use` hooks and approval checks, which run *before* the fan-out.
- `post_tool_use` hooks, `on_tool_response` callbacks, the behaviour's
  `:after_tool`, and `Context.merge_deps`, which run *after* it.
- The result messages themselves — providers require call order.

Only the tool executions overlap. Per-tool timeouts remain
`Nous.ToolExecutor`'s job; there is no second outer timeout. A crashed task
surfaces as a per-call tool error instead of sinking the turn.

Leave it off if your tools depend on sequential external side effects within a
single response — HTTP calls and DB writes will interleave. Tools already could
not observe each other's context updates within a turn (the run context is
snapshotted before the tool loop), so that part is unchanged.

If you build `%Nous.Agent{}` structs literally rather than through
`Nous.Agent.new/2`, add the field or accept its default.

### `Nous.AgentRunner` split into a facade plus submodules

Move-only refactor of a 2,188-line module. `Nous.AgentRunner` is now a facade
delegating to internal (`@moduledoc false`) submodules:

| Submodule | Responsibility |
|-----------|----------------|
| `Nous.AgentRunner.PromptAssembly` | Prompt and settings assembly |
| `Nous.AgentRunner.Streaming` | Stream wrapping and consumption |
| `Nous.AgentRunner.RequestDispatch` | Fallback chains, rate limiting, provider settings |
| `Nous.AgentRunner.ToolExecution` | Sequential/parallel tool pipeline: pre-stage (hooks, approval), fan-out, post-stage |
| `Nous.AgentRunner.ToolInvocation` | One tool call → one result message: executor dispatch, error formatting, spilling |

The public API — `Nous.AgentRunner.run/2,3`, `run_with_context/2,3`,
`run_stream/2,3` — and every telemetry event are unchanged. `Nous.AgentRunner`
stays the documented entry point and holds the canonical option docs that
`Nous.Agent` points at.

No action is required unless you reached into the module's internals, or you
match on module names in stack traces or telemetry metadata.

### Fixes that change what you observe

- **`run_stream/3` emits exactly one `{:complete, _}` event.**
  OpenAI-compatible streams yield two `{:finish, _}` events (the `finish_reason`
  chunk plus the end-of-stream marker) and the result wrapper previously emitted
  a `{:complete, _}` for each — the second one empty. If your consumer skipped
  the first completion, or deduplicated, or read output from the last event, it
  needs updating: the single event now carries the accumulated output.
- **`Nous.Message.extract_text/1` returns `""` for `content: nil`** instead of
  raising `FunctionClauseError`. Thinking models truncated mid-reasoning return
  assistant messages with only `reasoning_content` set; those no longer fail the
  whole run. A `rescue` around this call can go.
- **`Nous.Tools.SearchScrape` is gated on Floki**, like `Nous.Tools.WebFetch`.
  `floki` is an optional dependency (`{:floki, "~> 0.36", optional: true}`); if
  you use either tool, declare it in your own `mix.exs`. Apps that do not
  depend on Floki now compile without the undefined-module warnings.

## 0.17.0 to 0.17.3

These shipped as patch releases but contain breaking removals and renames.
Read this section if you are coming from 0.17.0.

### 0.17.1: three memory stores deleted

`Nous.Memory.Store.Muninn`, `Nous.Memory.Store.Zvec` and
`Nous.Memory.Store.Hybrid` are gone. They called functions no published
`muninn` or `zvec` release has ever exported, so no working code can have
depended on them. For Tantivy BM25 or HNSW vector search, implement the
`Nous.Memory.Store` behaviour in your application (see the
[memory guide](memory.md)).

### 0.17.2: Bumblebee embeddings move to an example

`Nous.Memory.Embedding.Bumblebee` moved to
`examples/memory/bumblebee_embedding.ex`. Copy it into your app, add
`bumblebee`/`exla` to your deps, start its `Registry` and `ServingSupervisor`
in your supervision tree, and replace
`embedding: Nous.Memory.Embedding.Bumblebee` with your module.

### 0.17.2: guard and Code Mode modules renamed

| Before | After |
|---|---|
| `Nous.Tools.UrlGuard` | `Nous.UrlGuard` |
| `Nous.Tools.PathGuard` | `Nous.PathGuard` |
| `Nous.Tools.RunCode` | `Nous.CodeMode.RunCodeTool` |

Behaviour is unchanged and there are no aliases: search and replace. Apps
rarely reference `RunCode` directly, since the runner injects it.

### 0.17.2: `net_runner` is optional

`Nous.Tools.Bash` and `:command` hooks need it. If you use either, add
`{:net_runner, "~> 1.4 and >= 1.4.1"}` to your deps. Without it both fail closed: Bash
refuses to run and `:command` hooks deny their events.

### 0.17.2: security defaults that change behaviour

- **Sub-agents inherit confinement and execution policy.** The parent's
  `:workspace_root`, `:session_id`, sandbox, permission policy and approval
  handler now always reach `delegate_task` / `spawn_agents` children; a
  template can only narrow them. Sub-agents that used to run unsandboxed under
  a sandboxed parent are now confined.
- **Sub-agent spawning is bounded.** An inline `model` argument must be in
  `:sub_agent_allowed_models` (default: the parent's model), a `spawn_agents`
  call may carry at most `:sub_agent_max_tasks` (10) tasks, and delegation
  stops at `:sub_agent_max_depth` (2). Each limit refuses with a tool error.
- **`InputGuard.Strategies.LLMJudge` defaults to `on_error: :drop`.** A judge
  that can't produce a verdict no longer reads as `:safe`; under `:any`
  aggregation the input is flagged `:suspicious`. Set `on_error: :safe` to
  restore fail-open.

## 0.17.3 to 0.18.0

Breaking hook semantics and two dependency floors, plus the new decision-model
features (additive; see [Decision Models](decision_models.md),
[DecisionGuard](decision_guard.md)).

### Dependency floors

- **Hackney** was an optional HTTP backend in this release. Its minimum
  version moved to 4.9, but chunked responses could bypass the body-size
  limit in 4.9.x. See [0.22.0](#0212-to-0220) for its removal.
- **llama_cpp_ex** (optional local inference) moved to 0.8.58 here. For a
  current install use `{:llama_cpp_ex, "~> 0.8.63"}`.

### Hooks

- **`:post_response` is blocking.** A `:deny` now ends the run with
  `{:error, %Nous.Errors.ResponseDenied{}}` (previously ignored), and the hook
  runs *before* `:on_llm_new_message` callbacks and plugins'
  `after_response/3`. `{:modify, %{response: text}}` rewrites the response.
  A logging hook that returns `:ok` is treated as `:allow`. Under
  `stream: true`, deltas already emitted cannot be recalled.
- **`Hook.timeout` is enforced for `:function` / `:module` hooks** (default
  10 s). The handler runs in a task, so `self()` and the process dictionary are
  not the run's. Set `timeout: :infinity` for a hook that needs them.
  `Hook.new/2` raises on a timeout that is neither a non-negative integer nor
  `:infinity`.
- **Equal-priority hooks run in registration order** (they ran in reverse).
  Agent hooks run before plugin-contributed hooks at the same priority.
- **The hook registry is rebuilt every run** from `agent.hooks` plus every
  plugin's `c:Nous.Plugin.hooks/2`. A `ctx.hook_registry` you set by hand is
  kept only when neither contributes a hook; put your hooks in `:hooks`
  instead.
- **`fail_closed: true` applies to `:post_tool_use`:** an erroring hook
  withholds the tool result instead of leaking it.
- **Non-blocking hooks see earlier hooks' modifications.**
- **With `parallel_tool_calls: true`, `:pre_tool_use` hooks of one response
  run concurrently.** Approvals stay serial.

### Fallback and runs

- `:active_model` is runtime-only: it is no longer in `result.deps` or a
  persisted context, and every run starts at the primary model. Code that read
  `result.deps[:active_model]` should use the `[:nous, :agent, :fallback,
  :used]` telemetry event instead.
- `run_with_context/3` (and `Nous.AgentServer` inbox runs) now build the hook
  registry from `agent.hooks`, so hooks fire after a session restore.

## 0.18.1 to 0.18.2

### InputGuard blocks when a detection strategy fails

**Behaviour change.** A strategy that errors, times out or returns
`{:error, reason}` used to upgrade a `:safe` aggregate to `:suspicious`, which
the default policy (`suspicious: :warn`) only warned about: the request still
went to the chat model with every tool. And under `:majority` / `:all`, where
`:fail_closed` defaulted to `false`, a run in which every strategy dropped was
`:safe`.

Now `:fail_closed` defaults to `true` in every aggregation mode, a drop counts
as a flagging vote against the configured strategy count, and when it could
change the outcome the result is fail-closed (`metadata.fail_closed: true`).
The policy handles that with a new key, `:dropped`, which defaults to `:block`
even when your policy map does not mention it. A `:suspicious` survivor no
longer keeps a drop at warning level under InputGuard. See
[Input Guard Fail-Closed](permissions.md#input-guard-fail-closed).

```elixir
# 0.18.2+ — keep failing closed, but warn and proceed as before
warn_on_drop = %{
  strategies: strategies,
  policy: %{suspicious: :warn, blocked: :block, dropped: :warn}
}

# 0.18.2+ — fail open (drops count as votes that did not flag)
fail_open = %{strategies: strategies, fail_closed: false}

Nous.run(agent, user_input, deps: %{input_guard_config: warn_on_drop})
```

The `Semantic` strategy's `:on_error` now defaults to `:drop` (it was `:safe`,
so an embedding outage passed the input). Pass `on_error: :safe` to keep the
old behaviour. `Nous.Plugins.DecisionGuard` is unchanged: its decision-model
errors still follow its own `:on_error`.

### Teams roles are enforced

**Behaviour change.** `Nous.Teams.spawn_agent(team, name, config, role: role)`
used to store the role and nothing else. Now a role's `allowed_tools` /
`denied_tools` become the agent's `Nous.Permissions.Policy` (combined with any
`:permissions` you pass; the stricter wins), its `system_prompt` is put in
front of the agent's instructions, and its `max_iterations` caps each run.
Blocked tools are hidden from the model and refused in Code Mode.

- A role that sets both lists now blocks a denied tool even if it is also
  allowed. `Role.apply_tool_filter/2` follows the same rule.
- `allowed_tools: []` now blocks every tool.
- `Role.researcher/0` now lists real tool names (`file_read`, `file_glob`,
  `file_grep`, `fetch_page`, the search tools, read-only `kb_*`, `recall` and
  the team tools). Custom roles must also use the exact tool names
  (`Nous.Tools.FileRead` is `"file_read"`, not `"read_file"`).
- An invalid `:role` value, including a `%Role{}` that fails
  `Role.validate/1` (e.g. `allowed_tools: "file_read"` or
  `max_iterations: 0`), returns `{:error, {:invalid_role, value}}`.
- `Nous.AgentServer` refuses to start with a `:max_iterations` that is not a
  positive integer.

### Skill `allowed_tools` is enforced

**Behaviour change.** While a skill with `allowed_tools` is active, the agent
can only see and call those tools; several active skills allow the union of
their lists. A skill without `allowed_tools` restricts nothing. A malformed
value now allows nothing (it used to be ignored), including a present but
empty `allowed_tools:` in frontmatter, and a comma- or space-separated string
is accepted. Use exact tool names (`file_read`, `file_grep`). `model_override`
is still not applied and now logs a one-time warning when a skill sets it.

### Scoped knowledge-base and memory access

- `kb_read`, `kb_link` and `kb_backlinks` no longer reach entries outside the
  configured `kb_id`; such an entry is reported as not found.
- Memory `forget`, and the auto-update reflection's `update`/`forget`, only
  act on memories inside the configured scope. `forget` returns
  `"not_found"` for an out-of-scope or unknown id (it used to report
  `"forgotten"` for any id).

### `Nous.Decisions.update_node/4` validates fields

Both decision stores raise `ArgumentError` for any key outside
`Nous.Decisions.Node.updatable_fields/0`, including string keys and `:id`.
The ETS store used to ignore such keys; the DuckDB store put them into the
SQL. Pass atom keys for real `Node` fields.

### Persisted contexts no longer carry nested credentials

Credential-shaped keys are now removed at any depth when a context is
persisted (for example `memory_config.embedding_opts.api_key`, `%Nous.Model{}`
API keys and headers in `sub_agent_templates`), not just at the top level.
Restoring works as before as long as you pass your runtime `deps` again, which
`Nous.AgentServer` already does on start and `load_context`.

### Dependency floors

- `{:net_runner, "~> 1.4 and >= 1.4.1"}` if you use `Nous.Tools.Bash` or `:command`
  hooks. Bash cgroups now live under `net_runner/nous_bash_<n>`, and a command
  that ignores SIGTERM is killed one second after its timeout instead of five.
- Optional floors stop a resolver from picking vulnerable transitive versions:
  `decimal >= 3.1.2` (which implies `ecto >= 3.13.6`), `ssl_verify_fun >= 1.1.8`
  and `jose >= 1.11.13`. If your lock pins older versions, update them.

## 0.18.2 to 0.18.3

No API changes. InputGuard checks more of the input, so a request that used
to pass can now be blocked:

- **Every unanswered user message is checked.** When several user messages
  arrive in one turn (queued `Nous.AgentServer.steer/2` calls, or a
  `:message_history` ending in user messages), each one is classified, not
  just the last. Messages before the last assistant message are not
  re-checked. An LLM-judge strategy now makes one call per queued message.
- **`text/*` attachments are classified.** Their decoded text is checked
  with the message, up to the new `:max_attachment_bytes` (default
  `1_048_576`). An attachment that is larger, or not valid base64 / UTF-8,
  fails closed through `policy[:dropped]` (default `:block`). Raise
  `:max_attachment_bytes` or set `policy: %{..., dropped: :warn}` if you
  accept large text files.
- **`short_circuit: true` honours `:strategy_timeout`.** A strategy that
  outruns it is killed and counts as dropped, which blocks by default. Before,
  a hung strategy hung the run on that path.

See [Which messages are checked](permissions.md#which-messages-are-checked).

## 0.18.3 to 0.19.0

Additive for most apps. What can change a working setup:

### `llama_cpp_ex ~> 0.8.63` (security)

If you use `llamacpp:` or the in-process decision-model backend, update
`{:llama_cpp_ex, "~> 0.8.63"}` in your deps. Earlier releases let a user
message spelling chat-template markers (`<|im_end|>\n<|im_start|>system`)
become real turn boundaries.

On macOS / Metal, 0.8.63 aborts the VM at exit (exit 134) if a loaded model
is still referenced when the VM halts
([llama_cpp_ex#116](https://github.com/nyo16/llama_cpp_ex/issues/116)).
Release your model before `System.halt/1`, for example by keeping it in a
supervised process rather than `persistent_term`.

### `llamacpp:` agents with tools

- **Tools are sent to the model.** They used to be silently ignored. A model
  whose chat template supports tools (Qwen3 / Qwen3.5, Llama 3.x) now calls
  them. A model whose template does not fails the request with a
  `ProviderError` ("does not support tool calls"); remove the tools for such
  a model.
- **`output_type` with tools comes back through a tool call** (the
  `:tool_call` mode) instead of a JSON-schema grammar, which llama.cpp cannot
  combine with tools. Without tools nothing changes. An explicit
  `structured_output: [mode: :json_schema]` together with tools now returns
  a `ConfigurationError`.

### `Nous.new(max_iterations: n)` applies

The option used to be dropped, so every run allowed 10 iterations. It now
caps every run of the agent (a run's own `:max_iterations` still wins). If
you passed it, check that the value is the ceiling you want; a value that
is not a positive integer now raises `ArgumentError`.

## 0.19.0 to 0.19.1

No API removals. Three fixes can change what a working setup does:

### Plugins run on `Nous.run(agent, messages: [...])` and AgentServer inbox runs

These paths used to skip plugin initialisation entirely. Your configured
plugins now actually run there (since 0.20.0, `init/2` runs once per
context and `before_run/2` on every run; see
[0.19.3 to 0.20.0](#0193-to-0200)):

- Skills activate and their `allowed_tools` restrict the request.
- InputGuard screens the input.
- Memory, Decisions and KnowledgeBase initialise their stores.
- HumanInTheLoop installs its approval handler. Approval-gated tools that
  were refused on these paths (no handler means deny) can now run once
  approved.

Code that builds a `%Nous.Agent.Context{}` and pattern-matches the whole
struct sees a new runtime-only field, `plugins_initialized`.

### Memory `:namespace` is a partition

With `:namespace` set in `memory_config`, recall, auto-inject, `forget` and
the auto-update reflection only see that namespace's memories, in every
`default_search_scope` mode including `:global`. `forget` reports another
namespace's id as `"not_found"`. To search across namespaces outside the
agent loop, call `Nous.Memory.Search.search/5` with an explicit `scope:`.
A config with no scope field and no namespace is still global; a store
shared by several tenants must set a scope field or `:namespace`.

### Knowledge-base health counts only the configured `kb_id`

`kb_health_check` and the health workflow count a link only when both ends
are entries of the configured `kb_id`, so `total_links` and the orphan list
can change for shared stores. Custom `Nous.KnowledgeBase.Store` backends:
the optional `link_endpoints/1` callback replaces `link_counts_by_source/1`
(see the [Knowledge Base guide](knowledge_base.md)). Without it the check
stays correct but calls `outlinks/2` once per entry.

## 0.19.2 to 0.19.3

No API removals. Four fixes can change what a working setup does:

### `max_iterations` is per run

Continued runs (`context:`, `run_with_context/3`, every AgentServer turn)
used to share one iteration counter for the whole conversation, so long
sessions eventually failed every prompt with `MaxIterationsExceeded`. Each
run now counts its own model requests. If you relied on `max_iterations` as
a budget for a whole conversation, count runs or tokens yourself.
`result.iterations` and the `[:nous, :agent, :run, :stop]` `iterations`
measurement are now per run too; dashboards that summed them per session
were double counting and now add up correctly.

### `Nous.run(agent, messages: [...])` sends the agent's prompt

The agent's `instructions` (or `system_prompt`), todo list and
structured-output instructions are now sent, exactly as for a string
prompt. The agent's prompt is authoritative: if your list (or
`message_history:`) starts with a `:system` message, the agent's assembled
prompt replaces it, and a warning is logged when the agent has
instructions and the replaced message does not start with them. Further
leading system messages that start with the agent's instructions (copies
left by older continuations) are dropped; any other system message, such as
the Summarization plugin's `[Conversation Summary]` or one in the middle of
the conversation, is kept. Passing `result.all_messages` back as
`message_history:` therefore sends the agent prompt once, with plugin
fragments once. An agent with no prompt of its own sends your list as
given. To send your own system message instead of the agent's, pass
`system_message: :caller`; the messages are then sent as given (any other
value raises `ArgumentError`). Code that relied on this path sending *no*
system prompt should use an agent without instructions.

### Plugin system prompts on continued runs

A plugin's `system_prompt/2` now runs at the start of every run, not only
the first run of a context, so its fragment reflects the new input.

### `seed` reaches the provider

`model_settings: %{seed: n}` is now sent by every OpenAI-style provider
(`seed`) and Mistral (`random_seed`); responses become more reproducible.
Anthropic has no seed parameter and logs a one-time warning instead. If you
used `extra_body: %{seed: n}` as a workaround, it still works and wins over
`:seed`. Custom providers built with `use Nous.Provider` and the default
request builder now forward `seed`; pass `seed_param: "name"` to rename it
or `seed_param: nil` if the API rejects it.

## 0.19.3 to 0.20.0

The old suite-based `Nous.Eval` is removed with no shim, and several runner
fixes change what plugins, results and telemetry handlers see.

### Plugin `init/2` runs once per context; per-run work moves to `before_run/2`

`init/2` used to run again on every continued run (`context:`), which reset
plugin state between turns. It now runs once per context lifetime: a
previous run's `result.context` passed back through `:context`,
`run_with_context/3` or an AgentServer turn is not initialised again. A
fresh, hand-built or deserialized context is initialised once
(`plugins_initialized` is runtime-only), so `init/2` should reuse state
already in `ctx.deps`.

Move per-run work (resetting "done this run" flags, re-deriving per-run
options) into the new optional `before_run/2` callback, which runs at the
start of every run, after `init/2`:

```elixir
# Before 0.20.0 — ran on every run
def init(_agent, ctx), do: put_in(ctx.deps[:checked_this_run], false)

# 0.20.0+ — init/2 once per context, before_run/2 every run
def init(_agent, ctx), do: ctx
def before_run(_agent, ctx), do: put_in(ctx.deps[:checked_this_run], false)
```

`Nous.Plugins.HumanInTheLoop` and `Nous.Plugins.InputGuard` no longer define
`init/2`; if you called their `init/2` directly, call `before_run/2`.

### `result.new_messages` is what this run appended

It holds the run's user prompt, then its assistant and tool messages, plus
any memory or knowledge-base context injected during the run. It no longer
repeats earlier turns on `:context`, `run_with_context/3`,
`:message_history` or `messages:` runs, and turn 1 now includes the
prompt. For `run_with_context/3` and `messages:`, it starts at the user
messages the transcript ends with. To keep history yourself, concatenate
every run's `new_messages`.

The result gains `new_messages_truncated?` (always present). It is `true`
when compaction folded part of the run into a summary of earlier history,
or the transcript was rewritten under the run; `new_messages` then holds
only what survived.

### Telemetry

- `[:nous, :rate_limiter, :unavailable]` metadata key `agent` is renamed
  `agent_name`. Update handlers that read it.
- `[:nous, :agent, :run, *]` now also fires from `run_with_context/3` and
  `run_stream/3` (so from AgentServer inbox runs and
  `Nous.run(agent, messages: ...)`). `:stop` fires after a successful
  structured-output retry; `:exception` carries `model_name` and the real
  stacktrace when the run raised.
- Every event carries the correlation keys `trace_id`, `agent_run_id`,
  `parent_agent_run_id` and `tool_call_id` (`nil` outside a run). Handlers
  that pattern-match a whole metadata map must allow the new keys.

### Profiles

- `Nous.Agent.Context.serialize/1` writes version 4 (adds `profile_id`).
  Versions 1–3 still deserialize; older Nous releases reject v4 blobs.
- New struct fields: `%Nous.Agent{profile: nil}`,
  `%Nous.Tool{base_description: nil}` and
  `%Nous.Agent.Context{profile_id: nil}`. Update code that matches whole
  structs.
- `Nous.Agent.new/2` and `Nous.new/2` raise `ArgumentError` when both
  `instructions` and `system_prompt` are set. Keep one.
- The tool-schema cache is cleared at the start of every run, and
  `result.context.tool_schema_cache` is always `nil`. A continued context or
  AgentServer turn sends the tools it has now; an edited tool used to keep
  its old description.
- When a continued context's profile differs from the agent's, the system
  prompt is rebuilt. A leading system message the runner wrote is replaced;
  one you kept with `system_message: :caller` makes the run return
  `{:error, %Nous.Errors.ProfileError{reason: :system_message_diverged}}`.
- AgentServer seeds the context's system prompt from the built agent
  (function instructions seed `""`).
- Decision guards read a tool's `base_description` when set, so they see
  the developer's text rather than a profile's override.

### The old `Nous.Eval` is removed

`Nous.Eval.Suite`, `TestCase`, `Runner`, `Result`, `Metrics`, `Config`,
the evaluators, the old `Reporter`, `YamlLoader`, the scalar `Optimizer` and
the old `mix nous.eval` are gone, and `mix nous.optimize` now runs a
different optimizer. The replacement is a task module (`use Nous.Eval`), a
dataset, and `Nous.Eval.run/2` (or `mix nous.eval --task MyApp.Evals.Weather`).

| Removed | Replacement |
|---------|-------------|
| `Suite`, `TestCase`, `agent_config` | A `use Nous.Eval` task module: `agent/1`, `dataset/0`, `scorers/0` |
| `YamlLoader` | A dataset file (Elixir, YAML or JSONL); YAML needs `schema: nous.case/1` and `cases:`, unknown keys are errors |
| `ExactMatch` evaluator | `Nous.Eval.Scorers.Equals` |
| `FuzzyMatch` evaluator | `Nous.Eval.Scorers.Similarity` |
| `ToolUsage` evaluator | `Nous.Eval.Scorers.Trajectory`, `Nous.Eval.Scorers.ToolArgs`, `Nous.Eval.Scorers.ToolCount`, `Nous.Eval.Scorers.NoToolErrors` |
| `Schema` evaluator | `Nous.Eval.Scorers.OutputSchema` |
| `Contains` evaluator | `Nous.Eval.Scorers.Contains` (an empty list or invalid regex is now a config error) |
| `LLMJudge` evaluator | `Nous.Eval.Scorers.Judge` |
| `Reporter.print` | `Nous.Eval.Reporter.render/2` with `format: :console`, `:markdown` or `:json` |
| `run_ab` | `Nous.Eval.Compare.compare/3` on two stored runs |
| `retry_failed` | Removed; run `k` samples per case and read the statistics |
| `Config.cost_config` | Removed; prices come from `Nous.Usage.Pricing` and `config :nous, :model_prices` |
| `Nous.Eval.Optimizer` (temperature/model/max-tokens search), `mix nous.optimize --suite` | `Nous.Eval.Optimizer.run/2` / `mix nous.optimize --task` search the agent's instructions and tool descriptions and return a `Nous.Profile` (see the [Profiles and Optimization guide](profiles.md)); scalar settings are not searched |

```elixir
defmodule MyApp.Evals.Weather do
  use Nous.Eval

  alias Nous.Eval.Scorers.{Contains, NoToolErrors}

  @impl Nous.Eval
  def dataset do
    [%{id: "paris", input: "Weather in Paris?", scorers: [{Contains, values: ["Paris"]}]}]
  end

  @impl Nous.Eval
  def scorers, do: [NoToolErrors]

  @impl Nous.Eval
  def agent(_ctx), do: Nous.new("openai:gpt-4o-mini", tools: [&MyApp.Tools.weather/2])
end

{:ok, run} = Nous.Eval.run(MyApp.Evals.Weather, k: 3, seed: 1)
IO.puts(Nous.Eval.Reporter.render(run, format: :console))
```

Behaviour differences to expect:

- `Nous.Eval.Scorers.Judge` requires a `judge:` model (no fallback to the
  agent's model) and has no hidden 0.6 threshold: non-binary scales need
  `threshold:`. A verdict outside the scale is a scorer error, not `0.0`.
- A scorer error is not a failure: a sample with any scorer error is
  `:error`, and `mix nous.eval` exits 2.

### Optional store dependencies bumped

`exqlite` `~> 0.27` → `~> 0.43` and `duckdbex` `~> 0.5` → `~> 0.7`. The
memory and decision stores need no API change; update your own pins if you
use these libraries.

## Upgrading scoped conversations

When upgrading from 0.20.1 to 0.21.0, existing unscoped conversations continue to use version 4 snapshots. If you opt into authenticated runs with `principal:`, snapshots use version 5 and store the tenant and user identifiers. Upgrade every process that reads those snapshots before enabling authenticated runs. On restore, authorize access to the conversation and supply the current principal and application dependencies. [Named agents and MCP tools](agent_definitions.md#identity-and-memory)

## 0.21.2 to 0.22.0

- Update Mint to at least 1.12 and HPAX to at least 1.1.1. Replace Decimal
  3.2.0 with 3.2.1 or later. Run `mix hex.audit` against your application's lock.
- Review MCP permission rules: tools default to `:execute` unless the registration
  sets `:category`. Expect fenced results with a 256 KiB default limit.
- If you need ETS workflow checkpoints for more than 24 hours or more than
  10,000 entries, configure `:workflow_checkpoint_ets` before first use.
- Use streaming callbacks rather than per-delta callback telemetry events.
- `Nous.new/2` and `Nous.Agent.new/2` raise `ArgumentError` for unknown options
  instead of silently discarding them. Move `temperature:`, `max_tokens:` and
  `extra_body:` into `model_settings: %{...}` and pass `deps:` to `Nous.run/3`.
- Set each hosted [provider's own API key](providers.md#api-keys). Groq,
  OpenRouter and Together no longer rely on OpenAI credentials. Pass a
  gateway-specific key explicitly for a non-OpenAI `base_url:`.
- **Breaking: the Hackney backends were removed.** If you already use the
  Req/Finch defaults or a custom backend, no change is needed. Otherwise:
  - Remove `backend: Nous.HTTP.Backend.Hackney` and
    `stream_backend: Nous.HTTP.StreamBackend.Hackney` from calls. Remove
    corresponding `:http_backend` and `:http_stream_backend` settings under
    `:nous`. Unset `NOUS_HTTP_BACKEND` and `NOUS_HTTP_STREAM_BACKEND` if
    they select Hackney, or set them to `req`.
  - Remove `config :nous, :hackney_pool` and any direct `:hackney` dependency
    added only for Nous. Use `:finch_pools` for pool sizing.
  - Check slow stream consumers: Req buffers chunks up to an 8 MiB
    high-water mark instead of pulling one chunk at a time. See
    [HTTP Backends](http_backends.md) for backpressure and custom transports.
- A [command hook](hooks.md#command-hooks) that exits successfully must leave
  stdout empty or write one valid JSON verdict. Invalid output is a hook error;
  a security gate should set `fail_closed: true`.

## 0.22.0 or 0.23.0 to 0.24.0

You can upgrade directly from 0.22.0. Only the core package was published
for 0.23.0. Eval, optimization, profile commands and native store implementations
are all included in `{:nous, "~> 0.24.0"}`.

If you used the split projects from source, remove `:nous_eval`, `:nous_sqlite`,
`:nous_duckdb`, `:nous_eval_sqlite` and `:nous_eval_duckdb` from your dependencies
to avoid duplicate modules. Add only the drivers you use, then run `mix deps.get`.

| What you use | Dependency besides `:nous` |
|---|---|
| ETS, applied profiles, Eval with its default file store, profile or optimization commands | None |
| SQLite memory or Eval | `{:exqlite, "~> 0.43"}` |
| DuckDB memory, decisions, Eval or Parquet imports | `{:duckdbex, "~> 0.7"}` |

Keep your `config :nous` keys, module names, store paths, profiles and baseline
labels. Eval defaults to `file:.nous/eval`. No database conversion is required.
To roll back with native stores, stop writers and restore the 0.22.0 dependencies
and lockfile before rebuilding and reopening the same files.

When upgrading from 0.22, use `Nous.CanonicalJSON` for stable hashes and
`Nous.Eval.Telemetry.all_events/0` for the combined catalog. The
[offline task](evaluation.md) is an example script, not a compiled module.

Test helpers are no longer compiled into production. In `test/test_helper.exs`,
load only the scripts your suite uses:

```elixir
Code.require_file(Application.app_dir(:nous, "priv/test_support/tool_testing.exs"))
Code.require_file(Application.app_dir(:nous, "priv/test_support/memory_store_conformance.exs"))
Code.require_file(Application.app_dir(:nous, "priv/test_support/eval_store_conformance.exs"))
```

## 0.24.0 to 0.25.0

No changes are required unless you want to enable monitoring. If you used
the standalone Nous UI exporter, remove its startup code and stop it before
enabling `Nous.Monitoring`. Use `:endpoint` instead of `:url` and provide
the project's `events:write` key. Keep the same separate `:session_key` to
continue grouping sessions. Restart the producer with the new configuration.

For selected turns, pipe the result of `Nous.run/3` into
`Nous.Monitoring.capture_result/1`. This also requires `content:write`.
Use `Nous.Monitoring.flush/0` before exiting a script.

## 0.25.0 to 0.26.0

If you used `Nous.MCP.Adapters.Anubis`, replace the old MCP dependency with `{:conduit_mcp, "~> 0.11.6"}` and supervise a `ConduitMcp.Client` for each authorized connection. Return `{:ok, {Nous.MCP.Adapters.Conduit, client_name}}` from `connect/1`, using the client's configured `:name` rather than a supervisor PID. See the [connection examples](agent_definitions.md#bind-mcp-connections-at-run-time).

Custom `Nous.MCP.Adapter` implementations, agent selections and tool grants do not change.

## 0.26.0 to 0.27.0

If you use [decision models](decision_models.md), check these settings before upgrading:

- **Local score cutoffs.** Local `:score` answers now use the probability-weighted
  mean of the levels, divided by the reported probability mass. Recheck rules
  calibrated against a median or rounded probabilities. HTTP adapters keep
  the server's reported score.
- **Backend answers.** Check that each declared option appears once, the
  probabilities sum to one within rounding tolerance, and the selected option
  is tied for or has the highest probability. Invalid distributions no longer
  produce usable decisions. Check your fallback for `:invalid_response`.
- **Workers AI request size.** Review chunking and explicit `max_state_tokens:`
  overrides. The default window now depends on the model and includes questions.
  Known Clef models reject requests with more than 64 questions before sending.
  Reducing a joint question set can change the answers; retest it as a unit.

The standalone API and offline [Decision Check](decision_models.md#decision-check)
are opt-in. Existing applications do not start recording decisions on upgrade.

## Related guides

- [Providers](providers.md) — provider matrix, configuration, and defaults.
- [Vertex AI setup](vertex_ai_setup.md) — service accounts, Goth, regions.
- [Permissions](permissions.md) — policies, approval handlers, tool categories.
- [Decision Graph](decisions.md) — the store `query/3` API behind the deprecated helpers.
- [Observability](observability.md) — telemetry events and default handlers.
- [Hooks](hooks.md) — lifecycle interception and `fail_closed`.
- [Troubleshooting](troubleshooting.md) — symptoms and their causes.
