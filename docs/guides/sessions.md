# Supervised sessions

Use `Nous.AgentServer` when a conversation should outlive a request or a browser
connection. Nous starts the registry and dynamic supervisor. You supply a session
ID, a configuration **map** (not the return value of `Nous.new/2`), and a PubSub
server if you want notifications.

## Start a session and send a turn

Run this in `iex -S mix` with `OPENAI_API_KEY` set and `{:phoenix_pubsub, "~> 2.1"}`
in your dependencies. In a Phoenix app, use your existing PubSub server instead
of starting a second one.

```elixir
alias Nous.{AgentDynamicSupervisor, AgentRegistry, AgentServer}

{:ok, _sup} = Supervisor.start_link([{Phoenix.PubSub, name: Demo.PubSub}], strategy: :one_for_one)
id = "chat-#{System.unique_integer([:positive])}"
config = %{model: "openai:gpt-4o-mini", instructions: "Answer briefly."}
opts = [pubsub: Demo.PubSub, persistence: Nous.Persistence.ETS]

:ok = Phoenix.PubSub.subscribe(Demo.PubSub, Nous.PubSub.agent_topic(id))
{:ok, pid} = AgentDynamicSupervisor.start_agent(id, config, opts)
:ok = AgentServer.followup(pid, "I named my cat Iris. What is her name?")

receive do
  {:agent_complete, result} -> IO.puts(result.output)
  {:agent_error, reason} -> IO.inspect(reason, label: "Run failed")
  {:agent_cancelled, reason} -> IO.inspect(reason, label: "Cancelled")
after
  60_000 -> IO.puts("Still waiting; the run has not been cancelled.")
end
```

Subscribe **before** sending input. The call returns `:ok` when it sends the
message, not when the agent answers. The `receive` above waits for a terminal
message and leaves progress messages in the IEx mailbox. A LiveView should
subscribe only when connected and handle messages in `handle_info/2`, not block
in `receive`.

The registry is local to a node. Starting a second server for a live ID returns
`{:error, {:already_started, pid}}`. On reconnect, authorize the user first,
then subscribe and look up the server:

```elixir
{:ok, ^pid} = AgentRegistry.lookup(id)
{:ok, ^pid} = AgentDynamicSupervisor.find_agent(id)
history = AgentServer.get_history(pid)
```

Neither knowing an ID nor finding a PID is authorization. Your application must
control access to the topic and the session. For scoped conversations, pass the
host's authenticated `principal:` in the supervisor options, including on
restart. A zero-argument resolver lets the server recheck the owner when reading
history, restoring a snapshot and publishing events. See [identity and memory](agent_definitions.md#identity-and-memory).

## Choose how to deliver input

A **turn** can span several **steps**: for example, a model request, a tool
call, then another model request using the tool result.

| Call | While running | While idle |
| --- | --- | --- |
| `followup/2` | Queue a new turn after the current one. | Start a turn. |
| `steer/2` | Add guidance to the next model request, without interrupting a tool. | Start a run. |
| `inject/2` | Add context to the next model request. | Queue it without spending a request. |
| `send_message/2` | Interrupt the current run and start a replacement. | Start a run. |

For example, add a note without waking an idle agent, then ask it a question:

```elixir
:ok = AgentServer.inject(pid, "The vet is closed on Tuesdays.")
:ok = AgentServer.steer(pid, "Can I take Iris to the vet on Tuesday?")
```

To replace the task instead of waiting for it, send a new prompt. Interrupting
a run does not undo tool side effects.

```elixir
:ok = AgentServer.send_message(pid, "Instead, list questions to ask the vet.")
```

## Handle PubSub messages

`Nous.PubSub.agent_topic/1` builds the topic. The server uses the `pubsub:`
option or `config :nous, pubsub: MyApp.PubSub`. With neither configured, runs
still work but there are no broadcasts. Route messages by their tags:

| Message | What to do |
| --- | --- |
| `{:agent_status, :thinking}` | Show that a run is starting. |
| `{:tool_call, %{id: id, name: name, arguments: args}}` | Track the call by ID. |
| `{:tool_result, %{id: id, name: name, result: value}}` | Match the result to its call. |
| `{:agent_delta, text}` | Append a streaming chunk, **only on a streaming path**. |
| `{:agent_response, output}` | Display the final answer. |
| `{:agent_complete, result}` | Read `result.output`, `result.usage`, `result.all_messages` and `result.context`. Do not append the same answer twice. |
| `{:agent_error, reason}` | End the busy state and handle the error. The reason can be an MCP tuple, not just text. |
| `{:agent_cancelled, reason}` | Clear the in-progress view. |
| `{:session_event, event}` | Track the `Nous.Session.Event` log, including turn and step boundaries. |

The built-in server does **not** turn on streaming. Do not wait for a delta
before showing a reply. For token-by-token updates, use `Nous.run/3` with
`stream: true` and `notify_pid:` as in the [LiveView guide](liveview-integration.md).
The session topic can also carry other callback messages, such as
`{:agent_message, message}`; the table is not an exhaustive mailbox pattern.

## Cancel without stopping the session

```elixir
case AgentServer.cancel_execution(pid) do
  {:ok, :cancelled} -> IO.puts("Cancellation requested")
  {:ok, :no_execution} -> IO.puts("Already idle")
end
```

Cancellation returns without waiting for the worker to shut down. The server
remains registered and can accept the next turn.

## Stop and resume

Without `persistence:` the conversation lives only in the server. With it,
the server saves the context asynchronously after a successful run and loads
it on startup before processing new input. A completion broadcast is **not** a
storage acknowledgement. For the first turn above, check that the initial
snapshot has landed before stopping the server:

```elixir
case Nous.Persistence.ETS.load(id) do
  {:ok, _snapshot} ->
    :ok = AgentDynamicSupervisor.stop_agent(id)
    {:error, :not_found} = AgentRegistry.lookup(id)
    {:ok, resumed} = AgentDynamicSupervisor.start_agent(id, config, opts)
    IO.inspect(AgentServer.get_history(resumed), label: "Restored conversation")
    :ok = AgentServer.followup(resumed, "What is my cat's name?")

  {:error, :not_found} ->
    IO.puts("No snapshot yet. Leave the server running and check again after a successful turn.")
end
```

Use the same ID and backend; supply the current tools and dependencies again in
`config`. `AgentServer.save_context/1` waits for the backend to save the server's
**current** context. It does not wait for a pending run to finish. To end the
session explicitly, call `AgentDynamicSupervisor.stop_agent(id)`. Stopping does
not delete saved data.

`Nous.Persistence.ETS` survives the session process, not a node restart. Its
entries can expire or be evicted. For durable storage implement `Nous.Persistence`
(`save/2`, `load/1`, `delete/1`, `list/0`). `Nous.Session` is a handle on an event
log, not a storage backend.
