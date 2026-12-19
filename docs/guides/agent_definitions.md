# Named agents and MCP tools

An agent definition produces a reusable `%Nous.Agent{}`. Use Elixir to declare tools alongside their implementations. Use a YAML or JSON file when the application provides implementations and the file selects them by name.

```elixir
import Nous.DSL

triage =
  agent "Support triage" do
    model "openai:gpt-4o-mini"
    fallback ["ollama:qwen3"]
    instructions "Read the ticket and draft a reply."
    mcp helpdesk: [:get_ticket]
  end
```

A default `prompt` runs with `Nous.run(agent)`. An explicit prompt replaces it for one run. For the unreleased model-first DSL, move the provider string to the `model` declaration, put the agent name after `agent`, and wrap each fallback chain in a list. The `Nous.new/2` constructor still takes the model first.

## Local tools

Declare `tool miles(km: :number), fn km -> km * 0.621371 end` for a positional lambda. Its signature supplies the tool name, required argument names, types and argument order. A typed block with a description also works. Use `tools [MyApp.LookupOrder]` for a reusable module. It implements `c:Nous.Tool.Behaviour.execute/2` and receives the tool context first and string-keyed arguments second. `Nous.Tool.Schema` generates tool metadata for modules. The same runner validates arguments and enforces permissions for all forms.

## Bind MCP connections at run time

Register each connection once in application config. The qualified public name, such as `helpdesk__get_ticket`, identifies the tool in permissions, approvals and traces.

```elixir
config :nous, :mcp,
  helpdesk: [connection: MyApp.Helpdesk, requires_approval: ["close_ticket"]],
  docs: MyApp.Docs
```

A user-scoped connection can look up an already authorized client using the authenticated tenant and user. In this example, `MyApp.Connections` is application code that owns OAuth consent, token storage, refresh and client supervision. Its `fetch/3` returns `{:ok, handle}` or a connection error, such as `{:error, :authorization_required}`.

```elixir
defmodule MyApp.Helpdesk do
  @behaviour Nous.MCP.Connection

  @impl true
  def connect(%Nous.RunContext{principal: %{tenant_id: tenant, user_id: user}}) do
    with {:ok, client} <- MyApp.Connections.fetch(:helpdesk, tenant, user) do
      {:ok, {Nous.MCP.Adapters.Conduit, client}}
    end
  end

  def connect(_ctx), do: {:error, :unauthenticated}
end

defmodule MyApp.Docs do
  @behaviour Nous.MCP.Connection

  @impl true
  def connect(_ctx), do: {:ok, {Nous.MCP.Adapters.Conduit, MyApp.ServiceDocsClient}}
end
```

For the built-in adapter, add `{:conduit_mcp, "~> 0.11.6"}` to your application's dependencies. The second connection uses a service client. Add this child to your application's supervision tree:

```elixir
{ConduitMcp.Client,
 name: MyApp.ServiceDocsClient,
 transport: {ConduitMcp.Client.Transport.StreamableHTTP, url: "https://docs.example.com/mcp"}}
```

Return the configured `:name`, not the supervisor PID. The client negotiates the protocol in the background. For user-scoped credentials, `MyApp.Connections.fetch/3` should return the name of a client dedicated to that tenant and user. See the [Conduit client guide](https://hexdocs.pm/conduit_mcp/client.html) for HTTP, stdio and authorization options.

For authenticated runs, Nous passes only `%{tenant_id: tenant, user_id: user}` to Conduit for discovery and execution. Those IDs scope remembered approvals and are visible to Conduit hooks and policy telemetry. Use stable, opaque IDs. Runs without a principal share the client's service approvals. The principal does not replace the client's credentials.

Nous excludes protocol `_meta` from tool results, content blocks and embedded resources before sending them to the model. `structuredContent` is application data: all its fields are model-visible. If you enable Conduit's own payload capture, redact sensitive data there as well; it sees results before Nous filters them.

The agent discovers the selected schemas under that run’s authorization and resolves the connection again before each call. A missing connection, an empty catalog, or a missing selected tool returns an error. Approval requirements come from application configuration and tool policy. A transport failure after dispatch can return `:unknown_outcome`; reconcile the action with the remote service before initiating another write.

Each call also checks the current run’s grants and validates the approved arguments against the discovered object schema. Nested required properties, closed objects (`additionalProperties: false`), array items and boolean subschemas are enforced before dispatch. An unsupported assertion such as `$ref`, `pattern` or `format` causes discovery to return `{:error, {:mcp, alias, {:invalid_descriptor, remote_name}}}`. See `Nous.MCP` for supported constraints.

```elixir
case Nous.run(triage, "Draft a reply to ticket 1842", principal: current_scope) do
  {:ok, result} -> {:reply, result.output}
  {:error, {:mcp, "helpdesk", :authorization_required}} -> {:connect, :helpdesk}
  {:error, reason} -> {:error, reason}
end
```

After consent, start a new run with the current principal. Earlier calls may already have succeeded. `Nous.run_stream/3` advertises MCP tools; use `Nous.run/3` with `stream: true` for tool execution with streamed text.

## File definitions

```yaml
name: Support triage
model: openai:gpt-4o-mini
fallback: [ollama:qwen3]
mcp:
  helpdesk: [get_ticket]
instructions: Read the ticket and draft a reply.
```

```elixir
{:ok, triage} = Nous.load_agent("support.yml", mcp: %{"helpdesk" => ["get_ticket"]})
```

The loader accepts `.yml`, `.yaml` and `.json`. The extension selects the parser. `model` is required. Use an array for `fallback` even when there is only one alternative. Omit `prompt` to require the caller to supply the task.

For example, save this as `reviewer.json`:

```json
{
  "name": "Changelog reviewer",
  "model": "openai:gpt-4o-mini",
  "tools": ["file_read"],
  "instructions": "Quote the changelog entry for each change.",
  "prompt": "Summarize the Unreleased section of CHANGELOG.md."
}
```

```elixir
{:ok, reviewer} = Nous.load_agent("reviewer.json", tools: [Nous.Tools.FileRead])
{:ok, result} = Nous.run(reviewer, deps: %{workspace_root: File.cwd!()})
IO.puts(result.output)
```

The file selects `"file_read"` by its public tool name. The application grants the implementation through the loader. The same rule applies to plugin aliases in `:plugins` and remote tool names in `:mcp`. Supply `:permissions` on the loader for a host-controlled policy. Unknown fields, duplicate keys and ungranted tool names produce a load error before discovery or a model call.

## Identity and memory

Use `principal: %{tenant_id: tenant, user_id: user}` on each authenticated run. Both identifiers are nonempty strings. The host must authorize retrieval of a saved conversation. The runner also checks its stored owner before using the history, initializing plugins, or calling the model. Supply the current principal again on continuation. Authenticated snapshots store owner identifiers and omit live credentials and application deps. Rebuild the necessary deps when restoring a snapshot. For ownerless legacy history, the host may use `Nous.Agent.Context.claim_owner/2` after independently verifying ownership.

For supervised sessions, `Nous.AgentServer` accepts a zero-argument `:principal` function that looks up the current principal. Use it when access can expire while the server is alive. The host authorizes session lookup and PubSub subscriptions before exposing conversation data.

Enable `Nous.Plugins.Memory` and pass the host’s store in `deps[:memory_config]`. Set `scoped: true` when memory requires a principal. The run binds the tenant namespace and user ID and rejects incompatible supplied scope fields. Use the same stable agent ID and store across sessions to recall a preference. The support example seeds a language preference, blocks `remember` and `forget` through trusted local permissions, and disables automatic reflection. Ticket bodies still appear in the conversation and may be retained by the application’s transcript policy. [Support example and definition files](../../examples/examples.md#named-agents)
