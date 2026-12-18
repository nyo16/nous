# AGENTS.md

Quick reference for coding agents using Nous in an Elixir application. For the
library itself, see [Contributing](https://hexdocs.pm/nous/contributing.html).

## Minimal API surface

For a one-shot call, use `Nous.generate_text/2` or `Nous.stream_text/2`:

```elixir
{:ok, text} = Nous.generate_text("openai:gpt-4o-mini", "Explain GenServer in one sentence.")
IO.puts(text)

{:ok, stream} = Nous.stream_text("openai:gpt-4o-mini", "Write a haiku.")
Enum.each(stream, &IO.write/1)
```

`Nous.new/2` creates a reusable configuration, **not** a conversation. Pass
`context:` to continue a run or use [supervised sessions](https://hexdocs.pm/nous/sessions.html)
for a process per conversation.

```elixir
agent =
  Nous.new("openai:gpt-4o-mini",
    instructions: "You are a code reviewer. Cite files by name.",
    tools: [Nous.Tools.FileRead, Nous.Tools.FileGrep],
    model_settings: %{temperature: 0.2, max_tokens: 2_000},
    receive_timeout: 60_000,
    max_iterations: 10
  )

{:ok, result} =
  Nous.run(agent, "Find the supervision tree in lib/.",
    deps: %{workspace_root: File.cwd!()}
  )

IO.puts(result.output)
IO.inspect(result.usage.total_tokens)
# result.all_messages includes the transcript and tool calls.

{:ok, next} =
  Nous.run(agent, "Summarize the children.",
    context: result.context,
    stream: true,
    callbacks: %{on_llm_new_delta: fn _event, text -> IO.write(text) end}
  )
```

- Handle `{:error, reason}` in application code. For [structured output](https://hexdocs.pm/nous/structured_output.html), `result.output` can be a validated value rather than text.
- Unknown `Nous.new/2` options raise `ArgumentError`. Choose `instructions:` **or** `system_prompt:`, never both. Put sampling settings under `model_settings:`; vendor parameters belong there too, e.g. `model_settings: %{extra_body: %{top_k: 50}}` on a compatible endpoint.
- Put tool dependencies and plugin configuration in **`deps:` on `Nous.run/3`**. For example, enable `plugins: [Nous.Plugins.Memory]` on the agent and pass `deps: %{memory_config: %{store: Nous.Memory.Store.ETS}}` on the run. See [context](https://hexdocs.pm/nous/context.html) and [memory](https://hexdocs.pm/nous/memory.html).
- Use `Nous.run/3` with `stream: true` for a streaming tool loop or routing. `Nous.run_stream/2` returns an event stream for a single request, not a tool loop. Don't block a LiveView waiting on the model; see [LiveView integration](https://hexdocs.pm/nous/liveview_integration.html).
- A `profile:` must be a valid `Nous.Profile`; stale or invalid profiles raise `Nous.Errors.ProfileError`. Override per run or pass `profile: nil` to use the base text. See [profiles](https://hexdocs.pm/nous/profiles.html).

## Providers and credentials

Use `"provider:model"`, e.g. `openai:gpt-4o-mini`, `anthropic:claude-haiku-4-5`,
`groq:llama-3.3-70b-versatile` or `lmstudio:qwen3`. For `vllm:` pass an explicit
`base_url:`; use `custom:` with a base URL for other OpenAI-compatible servers.
An ordered `fallback:` list handles provider and model failures, not tool or
validation failures. See [providers](https://hexdocs.pm/nous/providers.html)
and [fallback chains](https://hexdocs.pm/nous/fallback.html).

For the hosted chat providers, explicit `api_key:` takes precedence over the
application's provider key, which takes precedence over the environment:
`OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GOOGLE_AI_API_KEY` (Gemini),
`MISTRAL_API_KEY`, `GROQ_API_KEY`, `OPENROUTER_API_KEY`, `TOGETHER_API_KEY`.
Never rely on the OpenAI key for another host. Use that host's own credential.

Req/Finch handles provider requests and streaming. For strict pull-based
streaming, implement `Nous.HTTP.StreamBackend` in the host application.
See [HTTP backends](https://hexdocs.pm/nous/http_backends.html) and the
[benchmark](https://hexdocs.pm/nous/http_backend_benchmark.html).

## Tools, plugins and named agents

- Pass `Nous.Tool.Behaviour` modules directly in `tools:` or use `Nous.Tool.from_function/2`. For two-argument tools, the run context comes **first**, then the model's string-keyed arguments. Declare a schema and leave `validate_args: true` enabled. See [tool development](https://hexdocs.pm/nous/tool_development.html).
- File and shell tools include `Nous.Tools.FileRead`, `Nous.Tools.FileWrite`, `Nous.Tools.FileEdit`, `Nous.Tools.FileGlob`, `Nous.Tools.FileGrep` and `Nous.Tools.Bash`. Register web functions by capture, e.g. `&Nous.Tools.WebFetch.fetch_page/2` (requires `{:floki, "~> 0.36"}`), `&Nous.Tools.TavilySearch.search/2` or `&Nous.Tools.BraveSearch.web_search/2`. Enable `parallel_tool_calls: true` only when external side effects can safely interleave.
- Bash and command hooks require `{:net_runner, "~> 1.4 and >= 1.4.1"}`. Both fail closed without it, even if the hook normally fails open. Use `Nous.Sandbox.run/2`, not `NetRunner.run/2` directly, to bound the kill timeout.
- In [Code Mode](https://hexdocs.pm/nous/code_mode.html), approving `run_code` does **not** approve its sub-calls. Check each gated sub-call with the real tool name and arguments; reject it without an approval handler. `:both` behaves like `:native` without a configured runtime. Measure the SDK prompt cost before switching.
- [Decision models](https://hexdocs.pm/nous/decision_models.html) classify rather than generate text. [DecisionGuard](https://hexdocs.pm/nous/decision_guard.html) fails closed on an error; a router can fall back to the agent's own model. Don't use routing as an authorization check.
- `import Nous.DSL` for named agents, or use `Nous.load_agent/2` with explicit host grants for tools, plugins and MCP. Supply `principal:` from the authenticated host on **every** scoped run, including continuation. Scope memory via `deps.memory_config`. Keep credentials in the connection provider and handle `{:error, {:mcp, alias, :authorization_required}}` as a host sign-in action. See [named agents and MCP tools](https://hexdocs.pm/nous/agent_definitions.html).

## Critical rules (security & correctness)

1. **Never use `String.to_atom/1` on untrusted input.** Match a literal allowlist or handle the failure of `String.to_existing_atom/1`. The atom table is finite.
2. **Fail closed on approval.** `Nous.Tools.Bash`, `Nous.Tools.FileWrite` and `Nous.Tools.FileEdit` require an `:approval_handler` in the run context. Don't disable this. Set `fail_closed: true` on security-sensitive [hooks](https://hexdocs.pm/nous/hooks.html).
3. **Don't bypass `Nous.PathGuard`.** Set `deps: %{workspace_root: root}` per run. Without a root, file tools use the current working directory and warn once per node. Reject traversal, outside paths and symlink escapes.
4. **Use permissions and confinement together.** Permissions decide whether a tool can run. `Nous.Sandbox.confine/2` wraps argv without spawning. The default `:danger_full_access` is unconfined and warns once. Set `sandbox: :read_only` or `sandbox: :workspace_write` per agent/run, or configure `:sandbox_mode` under `:nous`. These modes fence writes, **not reads or network access**. `FileGrep` is exempt from subprocess confinement. Refuse to run when a requested sandbox is unavailable; classify runner failure before denial. Never add an unconfined fallback. See [permissions](https://hexdocs.pm/nous/permissions.html).
5. **Validate user-controlled URLs.** Use `Nous.Tools.WebFetch` or `Nous.UrlGuard.validate_pinned/2` and connect to the vetted IP, not an unchecked `Req.get/1`. Recheck redirects. Block private, loopback, link-local and metadata addresses. When web tools can access sensitive data, restrict `deps[:web_fetch_allowed_hosts]` and require approval for `fetch_page` and `scrape_results`.
6. **Never evaluate model-controlled EEx.** `Nous.PromptTemplate` allows `<%= @var %>` substitution, not arbitrary `<% ... %>` blocks.
7. **Share sub-agent data only by explicit allowlist.** `:sub_agent_shared_deps` defaults to no data. Never withhold or weaken inherited `:workspace_root`, `:session_id`, sandbox, permissions, approval handler or `:decision_guard_config`. A child must retain DecisionGuard; other hooks belong only to the template that adds them. Templates can narrow policy, not widen it. Enforce inherited `:sub_agent_allowed_models` (parent's model by default), `:sub_agent_max_tasks` (10) and `:sub_agent_max_depth` (2); refuse violations instead of substituting.
8. **Register telemetry events** in the owning package's catalog. `Nous.Eval.Telemetry.all_events/0` combines core and Eval names for tracing and decoding.
9. **Fence untrusted text** quoted in judge or classifier prompts, including agent output, tool results and user input. Use a random boundary, never raw interpolation.
10. **Data files never mint atoms.** Validate eval, judge, guard and simulation files against literal allowlists. Reject unknown keys, roles, splits and scorers. Resolve named scorers through `config :nous, :eval_scorers`. Use the eval canonical JSON encoding for stable content hashes.
11. **Only reviewed config changes guard settings.** Calibration proposes patches; never auto-apply them. Guard prompts, questions and bands must not become optimizable profile components.
12. **Keep online eval off the request path.** Never make a process call from the emitter. Redact before scoring, storage or export. Treat new trace metadata as content unless explicitly allowlisted as structural data.

## Testing

Load `Nous.Tool.Testing` in `test/test_helper.exs` with `Code.require_file(Application.app_dir(:nous, "priv/test_support/tool_testing.exs"))`. For HTTP assertions, use Bypass
rather than mocking Req. Inside an ExUnit case with Bypass installed:

```elixir
test "agent returns the provider's answer" do
  bypass = Bypass.open()

  Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
    body = %{"choices" => [%{"message" => %{"role" => "assistant", "content" => "hi!"}}]}

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(200, JSON.encode!(body))
  end)

  base = "http://localhost:#{bypass.port}/v1"
  # The local provider permits loopback; custom: blocks private hosts by default.
  agent = Nous.new("lmstudio:test-model", base_url: base)
  assert {:ok, %{output: "hi!"}} = Nous.run(agent, "hello")
end
```

For offline runs, `Nous.ModelDispatcher.put_dispatcher/1` installs a process-local
dispatcher visible to spawned tasks. Include `metadata.usage` on assistant
messages. The override does not cross a GenServer boundary: for server-driven
runs, isolate changes to `:model_dispatcher` application config in `async: false`
tests and restore the previous value. Tag live-model tests `:llm` and exclude
them by default. Add `:nous_eval` for [evaluation and CI gates](https://hexdocs.pm/nous_eval/evaluation.html).

## What NOT to use

Use documented modules and functions in the [public API](https://hexdocs.pm/nous/api-reference.html).
Do not depend on `@moduledoc false` modules, private runner submodules, internal
ETS owners or implementation helpers. Use the documented entry points, including
`Nous.AgentRunner`, `Nous.AgentServer`, `Nous.Providers.HTTP`, the HTTP backend
behaviours and `Nous.Workflow.Engine`.

## Where to look for more

- [Getting started](https://hexdocs.pm/nous/getting_started.html) · [All guides](https://hexdocs.pm/nous/guides_index.html)
- [Examples](https://github.com/nyo16/nous/blob/master/examples/README.md) · [Intro notebook](https://github.com/nyo16/nous/blob/master/notebooks/01_intro_to_nous.livemd) · [Tools notebook](https://github.com/nyo16/nous/blob/master/notebooks/02_tools_and_agents.livemd) · [RAG notebook](https://github.com/nyo16/nous/blob/master/notebooks/03_rag_knowledge_base.livemd)
- Read the **Breaking** and behavioral changes in the [changelog](https://hexdocs.pm/nous/changelog.html) and [migration guide](https://hexdocs.pm/nous/migration_guide.html) before upgrading.
