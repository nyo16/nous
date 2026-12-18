defmodule Nous.Eval.Telemetry do
  @moduledoc """
  Telemetry events emitted by Nous Eval.

  Use `events/0` for Eval alone, or `all_events/0` to include the core
  [Nous events](https://hexdocs.pm/nous/Nous.Telemetry.html) captured by
  the trace collector.

  ## Simulator Events

  Emitted by `Nous.Eval.Simulator` during a simulated eval episode, under
  the episode's trace (so the eval trace collector stores them in order with
  the agent's runs). The simulator's own model calls run under another
  trace id (`sim_trace_id`) with role `:simulator`. `message` and `thought`
  are content keys.

    * `[:nous, :eval, :sim, :turn]` - one simulated user turn.
      * Measurement: `%{input_tokens, output_tokens, total_tokens}` (the
        simulator call; `0` for a scripted opener)
      * Metadata: `%{turn: integer (messages sent before it), source: :scripted |
        :llm, action: :message | :stop | :transfer | :out_of_scope, sent:
        boolean (the message went to the agent), message: string | nil,
        thought: string | nil, sim_model: string, sim_trace_id: string,
        template_version: string}`
    * `[:nous, :eval, :sim, :error]` - the simulator could not produce a turn;
      the episode ends as `:user_error`.
      * Measurement: `%{count: 1}`
      * Metadata: `%{turn, kind: :invalid_output | :run_failed |
        :fence_collision, reason: string}`
    * `[:nous, :eval, :sim, :episode, :stop]` - an episode ended.
      * Measurement: `%{duration: native_time, turns, agent_iterations,
        simulator_tokens}`
      * Metadata: `%{case_kind: :task | :adversarial, termination: :stop |
        :transfer | :out_of_scope | :max_turns | :agent_error | :user_error |
        :setup_error | :budget, end_state_status: :ok | :error | :none}`

  ## Online Eval Events

  Emitted by `Nous.Eval.Online` from its own processes, never from the
  request path. No metadata key carries content (no prompt, output, tool
  argument, error message or session id); `instance` is the configured
  instance name.

    * `[:nous, :eval, :online, :window]` - the coverage of one stats window
      (`:window_ms`, default one minute), emitted every window.
      * Measurement: `%{seen_roots, sampled, captured, dropped_admission,
        dropped_queue, dropped_store, lost, filter_error, session_key_missing,
        redaction_failed, scored, score_failed, skipped_budget, abandoned,
        stored}` (integers, counted during the window). `seen_roots` counts
        root runs (not eval-internal ones); `sampled` those the rate, the
        `agents` allowlist and the filter admitted; `captured` those admitted
        under `max_in_flight`; `stored` the samples written. `captured /
        seen_roots` is the effective capture rate under overload.
      * Metadata: `%{instance, window_ms}`
    * `[:nous, :eval, :online, :dropped]` - captures shed during the window,
      one event per reason with a non-zero count.
      * Measurement: `%{count}`
      * Metadata: `%{instance, reason: :admission | :queue | :store | :lost}`
        (`:admission` - `max_in_flight` reached at run start; `:queue` -
        `max_queue` reached at run stop; `:store` - the store refused a batch
        after its retries; `:lost` - the capture vanished with a restarted
        process)
    * `[:nous, :eval, :online, :redaction_failed]` - the redactor failed on a
      sample; the sample is stored without content.
      * Measurement: `%{count: 1}`
      * Metadata: `%{instance, kind: :raised | :thrown | :exited | :timeout |
        :invalid_return | :trace_id_changed | :skeleton_changed |
        :keys_changed | :not_json | :undecodable}`
    * `[:nous, :eval, :online, :score, :stop]` - one scorer finished on a
      sample.
      * Measurement: `%{duration: native_time, cost: float}` (`cost` in USD,
        `0.0` for scorers that call no model)
      * Metadata: `%{instance, rule, scorer, status: :ok | :error | :timeout |
        :skip | :skipped_budget}`
    * `[:nous, :eval, :online, :budget_exhausted]` - a model-calling scorer
      was skipped because the window's budget was spent or reserved.
      * Measurement: `%{spent: float, max_cost: float}`
      * Metadata: `%{instance, rule, scorer}`
    * `[:nous, :eval, :online, :handler_reattached]` - the online telemetry
      handler was found detached and attached again.
      * Measurement: `%{count: 1}`
      * Metadata: `%{instance}`
  """

  @events [
    [:nous, :eval, :sim, :turn],
    [:nous, :eval, :sim, :error],
    [:nous, :eval, :sim, :episode, :stop],
    [:nous, :eval, :online, :window],
    [:nous, :eval, :online, :dropped],
    [:nous, :eval, :online, :redaction_failed],
    [:nous, :eval, :online, :score, :stop],
    [:nous, :eval, :online, :budget_exhausted],
    [:nous, :eval, :online, :handler_reattached]
  ]
  @all_events Nous.Telemetry.events() ++ @events

  @doc "The simulator and online evaluation event names."
  @spec events() :: [[atom(), ...]]
  def events, do: @events

  @doc "All core and Eval event names, for trace collection and decoding."
  @spec all_events() :: [[atom(), ...]]
  def all_events, do: @all_events
end
