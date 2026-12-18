defmodule Compat.Eval do
  use Nous.Eval

  alias Nous.Eval.{Scorers.Contains, Trace}

  @impl true
  def agent(_context), do: Compat.Agent.applied()

  @impl true
  def dataset, do: [%{id: "status", input: "Status?"}]

  @impl true
  def scorers, do: [{Contains, values: ["ready"]}]

  def capture do
    :ok = Nous.ModelDispatcher.put_dispatcher(Compat.Agent)
    {:ok, run} = Nous.Eval.run(__MODULE__, k: 1, seed: 7)
    [%{verdict: :pass, output: "ready", trace: trace} = sample] = run.samples
    [_] = Trace.model_calls(trace)

    # Simulated-user events come from the Eval catalog, not the core agent.
    event = %Trace.Event{
      name: [:nous, :eval, :sim, :turn],
      at: List.last(trace.events).at + 1,
      seq: length(trace.events)
    }

    sample = %{sample | trace: %{trace | events: trace.events ++ [event]}}
    %{run | samples: [sample]}
  end

  def check(run, expected) do
    [%{outcome: :ok, output: "ready", verdict: :pass, trace: trace, trace_id: id}] = run.samples
    ^id = trace.trace_id
    [_] = Trace.model_calls(trace)
    %Trace.Event{name: [:nous, :eval, :sim, :turn]} = List.last(trace.events)
    1 = Enum.count(trace.events, &(&1.name == [:nous, :agent, :run, :stop]))

    # The core release is itself a fingerprint input. No other input should change.
    version = run.fingerprint["nous_version"]
    inputs = Map.put(Map.delete(expected.fingerprint, "id"), "nous_version", version)
    fingerprint = Map.put(inputs, "id", Nous.CanonicalJSON.hash(inputs))
    ^fingerprint = run.fingerprint
    profile_id = Compat.Agent.seal().id
    ^profile_id = fingerprint["profile_id"]
    dataset = expected.dataset_hash
    ^dataset = run.dataset_hash
  end
end
