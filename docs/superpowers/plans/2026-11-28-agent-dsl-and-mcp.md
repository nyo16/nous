# Named agents, tools and MCP implementation plan

**Goal**
Define an agent once in Elixir, YAML or JSON, then run it with the caller’s identity, tools and memory scope.

**Architecture**
An agent definition produces a regular `%Nous.Agent{}`. Lambdas, behaviour modules and selected MCP tools become ordinary `%Nous.Tool{}` values. Two MCP behaviours cover the parts that vary independently across applications: obtaining an authorized connection and speaking to a client library.

**Stack and starting point**
Elixir 1.18+, OTP 27+, ExUnit, the standard `JSON` module and the existing `yaml_elixir` dependency. The workspace already has a model-first DSL, typed inline tool blocks, file loaders, registry-based tool lookup and parity tests. Revise that work in place. The proposed MCP contracts and named-agent syntax below are implementation targets. The existing public `Nous.new(model, opts)` constructor continues to take a model.

**Design source**
The authoring examples and behaviour contracts agreed in this chat are recorded below. Use the checkboxes to implement and review each increment independently.

## Behaviour contracts

| Owner | Contract |
|---|---|
| Agent definition | `agent "Name" do … end` declares a reusable configuration. Construction and file loading perform local validation. Connection discovery happens at run time. |
| Local tool | Keep `Nous.Tool.Behaviour.execute(ctx, args)` and optional `metadata/0`, `schema/0`. Keep existing result, approval, timeout and context-update semantics. `Nous.Tool.Schema` remains the module DSL. |
| Lambda | `tool miles(km: :number), fn km -> km * 0.621371 end` declares the stable name, input types and argument order. The wrapper translates the validated string-keyed argument map into positional arguments. Use an existing context-aware capture or a module for work that needs the caller’s run context. |
| MCP connection | Proposed application callback `connect(Nous.RunContext.t()) :: {:ok, {module(), term()}} \| {:error, :unauthenticated \| :authorization_required \| :forbidden \| :unavailable}`. The returned module implements the adapter behaviour. The handle belongs to the host application. |
| MCP adapter | Proposed `list_tools(handle, cursor_or_nil)` returns `{:ok, tool_descriptors, next_cursor_or_nil}` or a tagged error. `call_tool(handle, remote_name, string_keyed_args)` returns `{:ok, result_data}` or a tagged error. Auth errors retain the connection’s error vocabulary. A remote tool failure and a call with an unknown outcome remain distinguishable. |
| Memory | Keep `Nous.Plugins.Memory` and `Nous.Memory.Store`. The host supplies the store and derives its scope from the authenticated caller. Memory tools and MCP tools use the same execution machinery. Only authorized host code supplies identity. |

## Four examples the implementation must support

Each assumes `import Nous.DSL`. A single application can use all four.

```elixir
agent "Standup coach" do
  model "openai:gpt-4o-mini"
  prompt "Ask what I shipped, what’s next, and what’s blocked."
end

agent "Trip calculator" do
  model "openai:gpt-4o-mini"
  instructions "Round distances to one decimal place."
  prompt "How many miles is a 42.2 km marathon?"
  tool miles(km: :number), fn km -> km * 0.621371 end
end

agent "Changelog reviewer" do
  model "openai:gpt-4o-mini"
  fallback ["anthropic:claude-sonnet-4-5", "ollama:qwen3"]
  tools [Nous.Tools.FileRead, Nous.Tools.FileGrep]
  instructions "Cite the file and line for each finding."
  prompt "Check the unreleased changelog against the implementation."
end

agent "Support triage" do
  model "anthropic:claude-sonnet-4-5"
  fallback ["openai:gpt-4o-mini"]
  mcp helpdesk: [:get_ticket], docs: [:search, :fetch]
  plugins [Nous.Plugins.Memory]
  instructions "Draft a reply in the user's preferred language and cite a source."
end
```

The equivalent support definition fits in one YAML document. JSON uses the same keys, strings and arrays.

```yaml
name: Support triage
model: anthropic:claude-sonnet-4-5
fallback: [openai:gpt-4o-mini]
mcp:
  helpdesk: [get_ticket]
  docs: [search, fetch]
plugins: [memory]
instructions: Draft a reply in the user's preferred language and cite a source.
```

The support application's connection module has a single responsibility. In this example, `MyApp.Connections.authorized_client/3` looks up a supervised client for the authenticated tenant and user, returning `{:ok, handle}` or a connection error from the table above.

```elixir
defmodule MyApp.MCP.Helpdesk do
  @behaviour Nous.MCP.Connection

  @impl true
  def connect(%Nous.RunContext{principal: %{tenant_id: tenant, user_id: user}}) do
    with {:ok, handle} <- MyApp.Connections.authorized_client(:helpdesk, tenant, user) do
      {:ok, {Nous.MCP.Adapters.Anubis, handle}}
    end
  end

  def connect(_ctx), do: {:error, :unauthenticated}
end
```

## Review focus

1. A default prompt and system instructions reach the provider in their respective user and system roles. An explicit task replaces the default for one run.
2. Argument declaration order survives JSON key reordering. Selecting a module from a file preserves its approval metadata.
3. A restored conversation, changed tenant, or delegated task cannot acquire a previous caller’s MCP or memory access.
4. A missing connection, a disconnected user, an empty catalog, and a missing selected tool produce distinguishable outcomes.
5. A remote write that times out after dispatch runs at most once per invocation. A remote response resembling a context update remains ordinary result data.

## Implementation sequence

### 1. Ship the named DSL and file contract

**Files**
`lib/nous/dsl.ex`, `lib/nous/agent/definition.ex`, `lib/nous/agent.ex`, `lib/nous.ex`, `.formatter.exs`, `test/nous/dsl_test.exs`.

- [x] Change the existing parity test first. Build the same named agent from Elixir, YAML, YML and JSON. Assert the agent name, model and exact fallback order. Require one primary model. Reject scalar fallbacks, repeated fallback fields in the DSL and non-model list entries. An omitted fallback or an empty array produces an empty chain.
- [x] Make the first DSL argument the name and move the primary model into `model`. Add an optional static `prompt` to the agent. Preserve existing instruction, plugin, model setting and constructor option handling. Keep generated names available to model-only files that already load successfully.
- [x] Add `Nous.run(agent)` and `Nous.Agent.run(agent)` for an agent with a default prompt. A missing default returns `{:error, :prompt_required}`. Support `Nous.run(agent, principal: principal)` with a default prompt. Preserve existing explicit-input, message-list and context-continuation entry points and their precedence.
- [x] Use a scripted dispatcher to assert the exact message roles and text in a default run and an override run, then run the same agent again to verify the default is intact. Exercise failover through the normal runner. Run `mix test test/nous/dsl_test.exs` to green.

### 2. Normalize local tools before introducing MCP

**Files**
`lib/nous/dsl.ex`, `lib/nous/agent/definition.ex`, `lib/nous/tool.ex`, `lib/nous/tool/behaviour.ex`, `test/nous/dsl_test.exs`. Reuse `Nous.Tool.Schema.build_json_schema/1` and `Nous.Tool.from_function/2`.

- [x] Test zero-, one- and two-argument typed lambdas, closures, a behaviour module, a context-aware capture and an existing tool struct. Call the two-argument tool with reversed JSON key order. Assert the named parameters still reach the correct positions. Reject an arity mismatch at definition time.
- [x] Support the short typed lambda form alongside the existing typed block form. Preserve the module’s validation, timeout and approval fields. Allow the host to register a named function-backed tool for file selection, e.g. `tools: [MyApp.Weather.tool()]`. The file contains only its stable name.
- [x] Reject ambiguous public tool names in the new definition API. Check duplicates again when the full runtime catalog is known. Test missing and edited approvals through the runner and keep trusted local `ContextUpdate` behaviour intact. Run the DSL, permissions and tool executor tests.

### 3. Bind identity and memory scope at run entry

**Files**
`lib/nous/run_context.ex`, `lib/nous/agent/context.ex`, `lib/nous/agent_runner.ex`, `lib/nous/agent_server.ex`, `lib/nous/plugins/sub_agent.ex`, `lib/nous/plugins/memory.ex`, `lib/nous/memory/scope.ex`. Add `test/nous/run_identity_test.exs`.

- [x] Add a host-supplied, run-only `principal:` with stable `tenant_id` and `user_id`. Expose it through `%Nous.RunContext{}` for tools. Bind it before plugins, memory retrieval or MCP discovery on every supported run path. A scoped conversation stores only the owner identifiers required to verify a later continuation. Tokens, client handles and the live principal never enter serialized contexts or model messages.
- [x] For authenticated continuation, compare the fresh principal to the owner on a context fetched through the host’s authorization layer. A missing or mismatched principal returns an error before any memory read or model call. Keep ordinary unscoped continuations working. A legacy ownerless snapshot requires the host to establish ownership before it can be used for a scoped conversation.
- [x] Cover fresh runs, in-memory continuation, save/restore, supervised runs and delegated runs. Bind the same identity on delegated work and intersect child connection/tool grants with the parent’s grants. A model-supplied argument, a template, shared deps and a tool context update cannot replace the principal or widen those grants.
- [x] When scoped memory is enabled, derive the tenant namespace and user ID from this verified binding; use a stable agent ID and the selected existing search scope. Fail before store access on conflicting configuration. Test two tenants with identical user IDs, two users of one tenant and a legitimate cross-session preference recall using a shared store. Run `mix test test/nous/run_identity_test.exs test/nous/memory/namespace_scope_test.exs test/nous/agent_server_test.exs`.

### 4. Discover authorized MCP tools and execute them through Nous

**Files**
Create `lib/nous/mcp/connection.ex`, `lib/nous/mcp/adapter.ex`, `lib/nous/mcp.ex`, and `lib/nous/mcp/adapters/anubis.ex`. Integrate with the definition loader, agent constructor, `lib/nous/agent_runner.ex`, `lib/nous/agent_runner/iteration_loop.ex`, `lib/nous/agent_runner/tool_invocation.ex` and the Code Mode sub-call path in `lib/nous/code_mode.ex`. Test in `test/nous/mcp_test.exs`.

- [x] Implement the two MCP behaviours in the contracts table. An application implements one connection callback; the library adapter implements two client callbacks. Use a scripted adapter first. Add Anubis as an optional integration and verify discovery and invocation against a local protocol fixture using the supported SDK version. The host supervises its HTTP or stdio connection, supplies secrets and handles OAuth consent, token storage and refresh. Document one user-scoped helpdesk and one service-scoped docs connection.
- [x] Register trusted aliases in application configuration, e.g. `config :nous, :mcp, helpdesk: MyApp.MCP.Helpdesk`. Require a caller-supplied allowlist when a file selects MCP tools, e.g. `mcp: %{"helpdesk" => ["get_ticket"]}` in the loader options. Its default is empty. Normalize selections to strings through explicit lookup. Reject unknown names; file contents cannot name executable modules, set endpoints, launch commands or choose credentials.
- [x] At run start, resolve selected connections under the fresh run context. Discover descriptors through all pages; detect a repeated cursor. Build wrappers only for the selected names and supplied object schemas. Reject missing names, ambiguous canonical names, and names the target tool format cannot represent. Keep the catalog per run. Two servers exposing `search` produce `docs__search` and `helpdesk__search`; a local tool with the same public name produces a configuration error.
- [x] Include the wrappers in the runner’s existing tool collection before permissions, hooks and provider schema generation. Share this integration with streaming. `run_stream/3` advertises tools; `run/3` with `stream: true` also executes them. Use a fallible preparation step: the existing plugin `tools/2` callback returns a plain list and cannot communicate a login challenge.
- [x] Resolve authorization again with the current context immediately before the remote call. Send only the original remote tool name and approved, validated arguments. Derive approval requirements from trusted local declarations/policy. Give remote wrappers zero automatic retries by default, including on an ambiguous transport failure. Preserve ordinary MCP content and structured output as data; remote keys resembling `__update_context__` cannot change deps or trigger a memory write.
- [x] Surface `{:error, {:mcp, alias, :authorization_required}}` to the host for a consent challenge during discovery **or invocation**. Preserve distinct reasons for unauthenticated, forbidden, unavailable and unknown-outcome failures. Propagate auth interrupts through native, parallel, streaming-agent and Code Mode execution; do not turn them into a model retry or provider fallback. A parallel sibling that already finished stays finished. The host may start a new run after reconnecting; a prior write is never replayed implicitly.
- [x] Test successful discovery/call, disjoint principals, revocation between listing and calling, disconnected auth, approval rejection, collisions, pagination, a post-dispatch timeout and a result containing reserved keys. Assert remote call counts and absence of secrets in the captured provider requests, serialized context and telemetry. Run `mix test test/nous/mcp_test.exs test/nous/code_mode_test.exs test/nous/permissions_test.exs`.

### 5. Publish four executable examples and verify the boundaries

**Files**
Add `01_standup.exs`, `02_trip_calculator.exs`, `03_changelog_reviewer.exs` and `04_support_triage.exs` under `examples/agent_dsl/`, plus `support.yml` and `support.json`. Update `README.md`, `examples/examples.md`, `AGENTS.md` and the unreleased changelog. Put executable example checks in `test/nous/agent_dsl_examples_test.exs`.

- [x] Run the four examples above through a process-scoped model dispatcher. The support example includes the concrete helpdesk connection module, both fixture definitions and an in-process fake adapter. Assert that an ordinary local tool, a selected remote tool and a preference lookup all work without external accounts.
- [x] Demonstrate a concrete retention policy in the support example. Seed the preferred language from a trusted user setting, use scoped recall, disable reflection, and block general-purpose memory writes for that agent. Verify the next session recalls the preference while the durable memory store contains no ticket body. Document conversation/transcript retention separately from long-term memory.
- [x] Document migrating the unreleased model-first DSL to the named block in the examples and a scalar fallback to a one-element list. Include how the host receives an auth challenge and resumes with freshly authorized identity.
- [x] Run `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix credo --strict` and `mix test`. Record the actual test totals, integration checks and any excluded live services.

**Delivery order**
Tasks 1 and 2 deliver the core authoring API independently. Task 3 provides the identity boundary that Task 4 consumes. Task 5 verifies the combined behaviour through the same entry points an application uses.

## Verification

`mix test --max-cases 6` passed 4,774 checks (320 doctests and 4,454 tests), with one skipped and 79 excluded. The excluded tags were `:llm`, `:llama`, `:decision_model` and `:cgroup_integration`. Formatting, compilation with warnings as errors, strict Credo and documentation generation with warnings as errors passed.

All four scripts ran with the offline dispatcher. The support example exercised local MCP fixtures and recalled a user preference from a second session. The Anubis integration exercised MCP over a loopback HTTP connection. Live OAuth consent, remote providers and stdio transport were outside this verification run.
