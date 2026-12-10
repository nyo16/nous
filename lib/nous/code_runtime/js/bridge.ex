defmodule Nous.CodeRuntime.JS.Bridge do
  @moduledoc false

  # The single Elixir function guest JavaScript may call, and the only route
  # from a program into this repo.
  #
  # It is the whole of tyrex's `:apply` allowlist: `[{__MODULE__, :call, 1}]`.
  # One module, one function, one arity - so the allowlist cannot be widened by
  # a program, and `Enum.count/1` is refused as loudly as `:erlang.halt/0`
  # (measured: "permission_denied: Enum.count/1 is not in the :apply
  # allowlist").
  #
  # ## Why the session is found by pid and not passed in
  #
  # Everything in `payload` came from model-authored JavaScript, so nothing in
  # it can be trusted to say which run is calling. `call/1` instead runs INSIDE
  # tyrex's own runtime process - that is where an allowlisted MFA is invoked -
  # so `self()` is the runtime's pid, which the guest cannot forge or influence.
  # The session registers itself under that pid before evaluating anything, and
  # the lookup is the authorization: an unregistered runtime gets no session and
  # therefore no tools.
  #
  # ## Why nothing here blocks
  #
  # An allowlisted MFA runs inline on the runtime's message loop, so while it
  # runs the runtime cannot process its own deadline message. tyrex documents
  # this and does not intend to change it (authorization deliberately lives
  # outside the isolate's blast radius). Two things follow, and both are load
  # bearing:
  #
  #   * a bridge call that waited for a tool would suspend the eval deadline for
  #     as long as the tool ran - measured upstream at 6s of bridge time under a
  #     500ms deadline - and would serialise every sub-call behind it, which
  #     would quietly reduce the scheduler's parallelism to one.
  #   * so tool work happens in the session's own processes, and every operation
  #     here is a bounded message round trip: submit hands off and returns a
  #     ticket, poll answers with whatever is already finished, log appends.
  #     The guest waits with a JS timer instead, which `setTimeout` supports
  #     while awaiting a reply (measured: 20 rounds of bridge + 5ms sleep in
  #     141ms).

  alias Nous.CodeRuntime.JS.Session

  @registry Nous.CodeRuntime.JS.Registry

  # Long enough that a busy session under a full parallel batch still answers,
  # short enough that a wedged session cannot hold the runtime's message loop
  # for the rest of the run. A timeout here is a bug in us, not in the program,
  # so it surfaces as a substrate error rather than a tool error.
  @session_timeout 5_000
  @max_poll_tickets 256

  @doc false
  @spec allowlist() :: [{module(), atom(), arity()}]
  def allowlist, do: [{__MODULE__, :call, 1}]

  @doc false
  @spec registry() :: atom()
  def registry, do: @registry

  @doc false
  @spec call(map()) :: map()
  def call(payload) when is_map(payload) do
    case Registry.lookup(@registry, self()) do
      [{session, _}] -> dispatch(session, payload)
      [] -> %{"error" => %{"kind" => "substrate", "message" => "no run is bound to this runtime"}}
    end
  end

  # A non-map payload cannot come from the prelude, so it is a program calling
  # the bridge through some route we did not build. Answer in the same shape a
  # program can read rather than raising: an exception here would surface as a
  # rejected promise with tyrex's own wording, which tells the model nothing
  # about what it did wrong.
  def call(_payload) do
    contract_error("bridge payload must be an object")
  end

  defp dispatch(session, %{"op" => "submit"} = payload) do
    tool = Map.get(payload, "tool")
    args = Map.get(payload, "args", %{})

    cond do
      not is_binary(tool) ->
        contract_error("submit requires a string tool name")

      not is_non_struct_map(args) ->
        contract_error("submit requires args to be an object")

      true ->
        Session.submit(session, tool, args, @session_timeout)
    end
  end

  defp dispatch(session, %{"op" => "poll"} = payload) do
    tickets = Map.get(payload, "tickets", [])

    cond do
      not is_list(tickets) ->
        contract_error("poll requires tickets to be a list of strings")

      length(tickets) > @max_poll_tickets ->
        contract_error("poll accepts at most #{@max_poll_tickets} tickets")

      not Enum.all?(tickets, &is_binary/1) ->
        contract_error("poll requires tickets to be a list of strings")

      true ->
        Session.poll(session, tickets, @session_timeout)
    end
  end

  defp dispatch(session, %{"op" => "log"} = payload) do
    stream = Map.get(payload, "stream", "stdout")
    line = Map.get(payload, "line", "")

    cond do
      stream not in ["stdout", "stderr"] ->
        contract_error("log requires stream to be \"stdout\" or \"stderr\"")

      not is_binary(line) ->
        contract_error("log requires line to be a string")

      true ->
        Session.log(session, stream, line, @session_timeout)
    end
  end

  defp dispatch(_session, payload) do
    contract_error("unknown bridge op: #{inspect(Map.get(payload, "op"))}")
  end

  defp contract_error(message) do
    %{"error" => %{"kind" => "contract", "message" => message}}
  end
end
