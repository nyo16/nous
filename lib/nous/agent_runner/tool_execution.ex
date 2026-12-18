defmodule Nous.AgentRunner.ToolExecution do
  @moduledoc false
  # Tool-call execution for Nous.AgentRunner: the pipeline one turn's tool
  # calls go through — pre-stage (callback, invalid-args short-circuit, Code
  # Mode collapse, pre_tool_use hook, approval), execution in call order or
  # fanned out, and the post stage (post_tool_use hook, callbacks, behaviour,
  # context update). Running one call and shaping its result is
  # `Nous.AgentRunner.ToolInvocation`. Internal to the runner.

  alias Nous.{CodeMode, Message, Messages, OutputSchema, Permissions, Tool, ToolCall}
  alias Nous.Agent.{Behaviour, Callbacks, Context}
  alias Nous.AgentRunner.{Instrumentation, ToolInvocation}
  alias Nous.Hook
  alias Nous.Telemetry.RunScope
  alias Nous.Tool.ContextUpdate

  require Logger

  # Outer ceiling (ms) for one parallel tool call whose tool declares no
  # timeout of its own. `Nous.Tool.t/0` permits `timeout: nil` and ToolExecutor
  # only arms its internal timer when `tool.timeout` is a positive number, so
  # nothing bounds such a call from the inside: a tool that hangs holds its
  # async_stream slot forever and wedges the entire agent run, with no
  # supervision escape. Five minutes is longer than any sane tool call yet
  # finite. Override with `config :nous, :parallel_tool_call_timeout_ms`.
  @default_call_timeout_ms :timer.minutes(5)

  # Slack (ms) added on top of a tool's own declared budget so the outer
  # ceiling never races ToolExecutor's timer. ToolExecutor re-raises
  # `ToolTimeout` into its retry path, so the inner timer must win and produce
  # a proper per-tool timeout result rather than an opaque outer task kill.
  @timeout_headroom_ms :timer.seconds(5)

  def handle_tool_calls(agent, behaviour, ctx, response, tools) do
    # Extract tool calls
    tool_calls = Messages.extract_tool_calls([response])

    if Enum.empty?(tool_calls) do
      ctx
    else
      # Separate synthetic structured output calls from real tool calls
      {_synthetic_calls, real_calls} =
        Enum.split_with(tool_calls, fn call ->
          name = ToolCall.field(call, :name)
          OutputSchema.synthetic_tool_name?(name || "")
        end)

      if Enum.empty?(real_calls) do
        # Only synthetic calls — structured output will be extracted by extract_output.
        # Don't execute them as tools; just stop the loop.
        Context.set_needs_response(ctx, false)
      else
        # Update usage to track tool calls
        ctx = Context.add_usage(ctx, %{tool_calls: length(real_calls)})

        tool_names = Enum.map_join(real_calls, ", ", &ToolCall.field(&1, :name))
        Logger.debug("Detected #{length(real_calls)} tool call(s): #{tool_names}")

        # Build run context for tool execution. This is the single construction
        # site for both the sequential and parallel paths below, so the session
        # sandbox and permission policies only have to be attached here. The
        # permission policy is the agent's narrowed by any `allowed_tools` the
        # active skills impose this request, so delegating tools inherit both.
        run_ctx =
          Context.to_run_context(ctx,
            sandbox: agent.sandbox,
            permissions:
              Permissions.Policy.strictest(
                agent.permissions,
                Permissions.request_policy(ctx)
              ),
            agent_name: agent.name
          )

        # Execute all real tool calls and collect results
        {tool_results, ctx} =
          if agent.parallel_tool_calls and length(real_calls) > 1 do
            run_tool_calls_parallel(real_calls, tools, run_ctx, behaviour, agent, ctx)
          else
            run_tool_calls_sequential(real_calls, tools, run_ctx, behaviour, agent, ctx)
          end

        # A behaviour can finish on a tool call (e.g. ReAct's final_answer).
        # Record the tool results without reopening a completed step.
        recorded = Context.add_messages(ctx, tool_results)

        ctx =
          if ctx.needs_response, do: recorded, else: Context.set_needs_response(recorded, false)

        # Record tool calls
        Enum.reduce(real_calls, ctx, fn call, acc ->
          Context.add_tool_call(acc, call)
        end)
      end
    end
  end

  # Sequential tool-call execution (the default): each call runs its full
  # pre/execute/post pipeline before the next call starts, so call N+1's hooks
  # and approval checks observe call N's context effects — the pre-stage runs
  # against the accumulating context, not the pre-turn snapshot.
  def run_tool_calls_sequential(real_calls, tools, run_ctx, behaviour, agent, ctx) do
    code_mode = CodeMode.resolve(agent)

    {results, ctx} =
      Enum.reduce_while(real_calls, {[], ctx}, fn call, {results, acc_ctx} ->
        span = start_span(call, agent, acc_ctx)

        {result_msg, acc_ctx} =
          case pre_stage_decision(call, tools, code_mode, agent, acc_ctx) do
            {:done, result_msg, info} ->
              stop_short_circuit(span, result_msg, info)
              {result_msg, acc_ctx}

            {:execute, call, approval} ->
              executed = ToolInvocation.invoke(tools, call, run_ctx, agent)
              finish_executed(span, call, approval, executed, tools, behaviour, agent, acc_ctx)
          end

        acc = {[result_msg | results], acc_ctx}

        case Nous.MCP.Runtime.status(run_ctx.mcp_runtime) do
          :ok -> {:cont, acc}
          {:error, _} -> {:halt, acc}
        end
      end)

    {Enum.reverse(results), ctx}
  end

  # The tool-call span (`[:nous, :agent, :tool_call, :start | :stop]`) opens
  # before the pre-stage and closes once the call's result message is final:
  # at a short-circuit, or after the post stage of an executed call. The
  # iteration is the model request that asked for the call; handle_response
  # has already counted that request by the time tools run.
  defp start_span(call, agent, ctx) do
    Instrumentation.tool_call_start(call, agent.name, max(ctx.iteration - 1, 0))
  end

  defp stop_short_circuit(span, result_msg, info) do
    Instrumentation.tool_call_stop(span, Map.put(info, :result, result_msg.content))
  end

  # A short-circuit's stop info. `approval` is `:not_required` for a call that
  # never reached the approval gate.
  defp short_circuit(outcome, error \\ nil) do
    approval = if outcome == :approval_rejected, do: :rejected, else: :not_required
    %{outcome: outcome, approval: approval, error: error}
  end

  # The post stage of an executed call, then the span's stop: `result` is the
  # post-hook content the model sees, `result_modified` whether a
  # post_tool_use hook rewrote it.
  defp finish_executed(span, call, approval, executed, tools, behaviour, agent, acc_ctx) do
    {raw_msg, context_updates, %{outcome: outcome, error: error}} = executed

    {result_msg, acc_ctx} =
      record_tool_result(call, raw_msg, context_updates, tools, behaviour, agent, acc_ctx)

    Instrumentation.tool_call_stop(span, %{
      outcome: outcome,
      approval: approval,
      result: result_msg.content,
      result_modified: result_msg.content != raw_msg.content,
      error: error,
      arguments: ToolCall.field(call, :arguments)
    })

    {result_msg, acc_ctx}
  end

  # Parallel tool-call execution (agent.parallel_tool_calls). Four stages keep
  # approval/post-processing semantics sequential while the pre_tool_use hooks
  # and the approved executions fan out:
  #   (a) screen, in call order: on_tool_call callback, invalid-args
  #       short-circuit, Code Mode collapse
  #   (b) pre_tool_use hooks, concurrently per call (pre_tool_hook_stage/4).
  #       Results keep call order. Escalations from decision hooks (their
  #       on_escalate, or the approval handler) come back to this process and
  #       run one at a time (run_stage/4), so human prompts never interleave.
  #   (c) approval check, serially in call order in this process
  #   (d) approved calls execute concurrently under Nous.TaskSupervisor;
  #       async_stream preserves input order. The stream carries a finite
  #       per-call ceiling (batch_call_timeout/2) plus on_timeout: :kill_task.
  #       ToolExecutor's per-tool timeout is *not* always armed — tool.timeout
  #       is nil-able and only enforced when positive — so this outer bound is
  #       all that stops one hung tool from blocking the run forever.
  #   (e) post-stage, in original call order: post_tool_use hook,
  #       on_tool_response callback, behaviour :after_tool, merge_deps
  # Tools cannot observe each other's context updates within a turn in either
  # mode (run_ctx is snapshotted before the loop); what changes vs sequential
  # is only the interleaving of external side effects, and that pre-stage
  # hooks see the pre-turn ctx rather than earlier calls' post-stage effects.
  def run_tool_calls_parallel(real_calls, tools, run_ctx, behaviour, agent, ctx) do
    code_mode = CodeMode.resolve(agent)
    spans = Enum.map(real_calls, &start_span(&1, agent, ctx))

    decisions =
      real_calls
      |> Enum.map(&screen_call(&1, code_mode, ctx))
      |> run_hook_stage_concurrently(tools, agent, ctx)
      |> Enum.map(fn
        {:approve, call} -> approval_decision(call, tools, agent, ctx)
        {:done, _, _} = done -> done
      end)

    approved = for {:execute, call, _approval} <- decisions, do: call

    call_timeout = batch_call_timeout(approved, tools)

    # Key executions by call id rather than relying on positional alignment
    # between `approved` and the async_stream output — robust to reordering and
    # to any future change in how the approved list is built. Provider tool_call
    # ids are unique within one response (they must be, to match tool results),
    # so a map keeps every result.
    #
    # The run's telemetry scope is bound into the task body explicitly, so
    # events in the tool skip the `$callers` walk.
    executed_by_id =
      Nous.TaskSupervisor
      |> Task.Supervisor.async_stream_nolink(
        approved,
        RunScope.bind(fn call ->
          {ToolCall.field(call, :id), ToolInvocation.invoke(tools, call, run_ctx, agent)}
        end),
        timeout: call_timeout,
        # Kill a task that blows the ceiling instead of blocking on it, so the
        # rest of the batch still drains.
        on_timeout: :kill_task,
        # Carry the input (call) on crash and timeout exits so failures keep
        # their attribution and surface as per-call tool errors.
        zip_input_on_exit: true
      )
      |> Map.new(fn
        {:ok, {call_id, executed}} ->
          {call_id, executed}

        {:exit, {call, :timeout}} ->
          {ToolCall.field(call, :id), ToolInvocation.timed_out(call, call_timeout)}

        {:exit, {call, reason}} ->
          {ToolCall.field(call, :id), ToolInvocation.crashed(call, reason)}
      end)

    {results, ctx} =
      decisions
      |> Enum.zip(spans)
      |> Enum.reduce({[], ctx}, fn
        {{:done, result_msg, info}, span}, {results, acc_ctx} ->
          stop_short_circuit(span, result_msg, info)
          {[result_msg | results], acc_ctx}

        {{:execute, call, approval}, span}, {results, acc_ctx} ->
          executed = Map.fetch!(executed_by_id, ToolCall.field(call, :id))

          {result_msg, acc_ctx} =
            finish_executed(span, call, approval, executed, tools, behaviour, agent, acc_ctx)

          {[result_msg | results], acc_ctx}
      end)

    {Enum.reverse(results), ctx}
  end

  # Per-call ceiling for the batch. async_stream applies one timeout to every
  # element, so take the largest budget in the batch: a shorter-lived tool is
  # still bounded from the inside by its own ToolExecutor timer.
  def batch_call_timeout(calls, tools) do
    calls
    |> Enum.map(&call_timeout_budget(&1, tools))
    |> Enum.max(fn -> default_call_timeout_ms() end)
  end

  def call_timeout_budget(call, tools) do
    name = ToolCall.clean_name(ToolCall.field(call, :name))

    case Enum.find(tools, fn t -> t.name == name end) do
      %Tool{timeout: timeout, retries: retries} when is_integer(timeout) and timeout > 0 ->
        # A timeout is terminal in ToolExecutor, but an ordinary failure still
        # retries and can arrive a millisecond under the deadline, so the call
        # may legitimately spend `timeout` ms on each of its `retries + 1`
        # attempts before it finally gives up.
        timeout * (retries + 1) + @timeout_headroom_ms

      _ ->
        # Unknown tool, or one declaring no timeout: nothing bounds it from the
        # inside, so the module default is the only budget it gets.
        default_call_timeout_ms()
    end
  end

  def default_call_timeout_ms do
    Application.get_env(:nous, :parallel_tool_call_timeout_ms, @default_call_timeout_ms)
  end

  # Pre-execution stage for one call in sequential mode: screen_call/3, the
  # pre_tool_use hooks, then approval. Returns {:done, result_msg, info} for a
  # short-circuit (invalid args, collapse, hook denial, approval rejection;
  # `info` is the tool-call span's stop outcome) or {:execute, call, approval}
  # with the final — possibly hook- or approval-edited — arguments. `ctx` is
  # the context whose hook registry and approval handler the call is judged
  # against: the accumulating one in sequential mode, the pre-turn snapshot in
  # parallel mode.
  def pre_stage_decision(call, tools, code_mode, agent, ctx) do
    with {:hooks, call} <- screen_call(call, code_mode, ctx),
         {:approve, call} <-
           pre_tool_hook_stage(call, tools, ctx.hook_registry, hook_env(ctx, agent)) do
      approval_decision(call, tools, agent, ctx)
    end
  end

  # The on_tool_call callback, invalid-args short-circuit and Code Mode
  # collapse. Always runs in the runner process, in call order.
  def screen_call(call, code_mode, ctx) do
    call_name = ToolCall.field(call, :name)
    call_id = ToolCall.field(call, :id)
    cleaned_name = ToolCall.clean_name(call_name)

    Callbacks.execute(ctx, :on_tool_call, %{
      id: call_id,
      name: call_name,
      arguments: ToolCall.field(call, :arguments)
    })

    # A call whose arguments JSON failed to parse was tagged by the provider
    # marshalling; it never reaches a tool.
    invalid_args = ToolCall.field(call, :_invalid_arguments)

    cond do
      is_binary(invalid_args) ->
        {:done, ToolInvocation.invalid_arguments(call_id, cleaned_name, invalid_args),
         short_circuit(:invalid_arguments)}

      CodeMode.collapsed?(code_mode, cleaned_name, call) ->
        {:done, code_mode_denial(call_id, cleaned_name), short_circuit(:collapsed)}

      true ->
        {:hooks, call}
    end
  end

  # The pre_tool_use hooks for one call. Returns {:done, denial} or
  # {:approve, call} (arguments possibly rewritten by a hook) for the approval
  # stage. `env` is a `tool -> env` function: only a decision hook makes it run.
  def pre_tool_hook_stage(call, tools, registry, env) do
    call_id = ToolCall.field(call, :id)
    cleaned_name = ToolCall.clean_name(ToolCall.field(call, :name))

    hook_payload = %{
      tool_name: cleaned_name,
      tool_id: call_id,
      arguments: ToolCall.field(call, :arguments)
    }

    hook_env = fn -> env.(find_tool(tools, cleaned_name)) end

    case Hook.Runner.run(registry, :pre_tool_use, hook_payload, hook_env) do
      :deny ->
        Logger.info("Tool '#{cleaned_name}' denied by hook")

        {:done, Message.tool(call_id, "Tool call was denied by hook.", name: cleaned_name),
         short_circuit(:hook_denied)}

      {:deny, reason} ->
        Logger.info("Tool '#{cleaned_name}' denied by hook: #{reason}")

        {:done,
         Message.tool(call_id, "Tool call was denied by hook: #{reason}", name: cleaned_name),
         short_circuit(:hook_denied)}

      {:modify, %{arguments: new_args}} ->
        # The approval gate runs on the modified call exactly as on an
        # untouched one: a tool gated ONLY by the permission policy (strict
        # mode / approval_required / execute-category) must not execute
        # ungated because a hook rewrote its arguments.
        {:approve, ToolCall.put_field(call, :arguments, new_args)}

      _ ->
        {:approve, call}
    end
  end

  # Stage (b) of the parallel path: run the pre_tool_use hooks of every
  # screened call concurrently, results in call order. Inline when there is
  # nothing to overlap, and when a hook opted out of bounding with
  # `timeout: :infinity`: such a hook relies on running in the calling
  # process, which a stage task is not. The context is NOT copied into the
  # tasks — only the registry and a pre-built env. A hook stage that crashes or
  # overruns its ceiling denies its call (fail closed).
  defp run_hook_stage_concurrently(screened, tools, agent, ctx) do
    pending = for {:hooks, call} <- screened, do: call
    registry = ctx.hook_registry
    hooks = if registry, do: Hook.Registry.hooks_for(registry, :pre_tool_use), else: []

    if length(pending) < 2 or hooks == [] or Enum.any?(hooks, &(&1.timeout == :infinity)) do
      env = hook_env(ctx, agent)

      Enum.map(screened, fn
        {:hooks, call} -> pre_tool_hook_stage(call, tools, registry, env)
        done -> done
      end)
    else
      tag = make_ref()

      base_env =
        if Hook.Registry.has_type?(registry, :decision),
          do: ctx |> Hook.Decision.env(agent.name) |> Map.put(:escalate_via, {self(), tag}),
          else: %{}

      env = fn tool -> Hook.Decision.with_tool(base_env, tool) end

      staged =
        pending
        |> run_stage(
          &pre_tool_hook_stage(&1, tools, registry, env),
          hook_stage_timeout(hooks),
          tag
        )
        |> Enum.zip_with(pending, fn
          {:ok, staged}, _call -> staged
          {:exit, reason}, call -> {:done, hook_stage_failed(call, reason), hook_failed(reason)}
        end)

      {decisions, []} =
        Enum.map_reduce(screened, staged, fn
          {:hooks, _call}, [staged | rest] -> {staged, rest}
          done, rest -> {done, rest}
        end)

      decisions
    end
  end

  defp hook_env(ctx, agent), do: &Hook.Decision.env(ctx, agent.name, &1)

  defp find_tool(tools, name), do: Enum.find(tools, fn t -> t.name == name end)

  # Outer ceiling for one call's hook stage, excluding time spent on
  # escalations (run_stage/4 pauses it while one runs). Every hook is bounded
  # on its own — a :function/:module/:command hook by its timeout, a decision
  # hook by `Nous.Hook.Decision.budget/2` — so the sum plus headroom is a
  # safety net that is always finite.
  defp hook_stage_timeout(hooks) do
    hooks
    |> Enum.map(fn
      %Hook{type: :decision, handler: %Hook.Decision{} = d, timeout: timeout}
      when is_integer(timeout) ->
        Hook.Decision.budget(d, timeout)

      %Hook{timeout: timeout} when is_integer(timeout) ->
        timeout

      # An invalid timeout is a hook error the runner returns at once.
      %Hook{} ->
        0
    end)
    |> Enum.sum()
    |> Kernel.+(@timeout_headroom_ms)
  end

  defp hook_stage_failed(call, reason) do
    call_id = ToolCall.field(call, :id)
    cleaned_name = ToolCall.clean_name(ToolCall.field(call, :name))
    Logger.warning("pre_tool_use hooks for '#{cleaned_name}' did not finish: #{inspect(reason)}")

    Message.tool(call_id, "Tool call was denied: pre_tool_use hooks did not finish.",
      name: cleaned_name
    )
  end

  defp hook_failed(reason), do: short_circuit(:hook_stage_failed, reason)

  # Runs `fun` on every item in its own task (`Nous.Hook.Runner.async_task/1`:
  # it dies with this process, so a cancelled run leaves no stage running) and
  # returns `{:ok, value}` or `{:exit, reason}` per item, in item order.
  #
  # While it waits, this process serves the stage's escalations: a decision
  # hook in a task sends `{tag, {pid, ref}, fun}` (`Nous.Hook.Decision` does,
  # via `env.escalate_via`) and blocks until `{ref, reply}`. They run here, one
  # at a time, which is what keeps human prompts from interleaving; an
  # escalation that raises is not approved. Each task is killed `timeout` ms
  # after it started, with time spent on escalations added back, so a human
  # who takes a while does not time the batch out.
  defp run_stage(items, fun, timeout, tag) do
    now = System.monotonic_time(:millisecond)

    running =
      items
      |> Enum.with_index()
      |> Map.new(fn {item, index} ->
        task = Hook.Runner.async_task(fn -> fun.(item) end)
        {task.ref, {index, task, now + timeout}}
      end)

    results = await_stage(running, %{}, tag)
    flush_escalations(tag)
    for index <- 0..(length(items) - 1)//1, do: Map.fetch!(results, index)
  end

  defp await_stage(running, results, _tag) when map_size(running) == 0, do: results

  defp await_stage(running, results, tag) do
    next_deadline = running |> Map.values() |> Enum.map(&elem(&1, 2)) |> Enum.min()
    wait = max(next_deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {ref, value} when is_map_key(running, ref) ->
        Process.demonitor(ref, [:flush])
        {{index, _task, _deadline}, running} = Map.pop!(running, ref)
        await_stage(running, Map.put(results, index, {:ok, value}), tag)

      {:DOWN, ref, :process, _pid, reason} when is_map_key(running, ref) ->
        {{index, _task, _deadline}, running} = Map.pop!(running, ref)
        await_stage(running, Map.put(results, index, {:exit, reason}), tag)

      {^tag, {pid, reply_ref}, escalation} ->
        if Enum.any?(running, fn {_ref, {_index, task, _deadline}} -> task.pid == pid end) do
          started = System.monotonic_time(:millisecond)
          send(pid, {reply_ref, run_escalation(escalation)})
          paused = System.monotonic_time(:millisecond) - started

          running =
            Map.new(running, fn {ref, {i, t, deadline}} -> {ref, {i, t, deadline + paused}} end)

          await_stage(running, results, tag)
        else
          await_stage(running, results, tag)
        end
    after
      wait -> await_stage_timeouts(running, results, tag)
    end
  end

  defp await_stage_timeouts(running, results, tag) do
    now = System.monotonic_time(:millisecond)

    {expired, running} =
      Map.split_with(running, fn {_ref, {_index, _task, deadline}} -> deadline <= now end)

    results =
      Enum.reduce(expired, results, fn {_ref, {index, task, _deadline}}, acc ->
        result =
          case Task.shutdown(task, :brutal_kill) do
            {:ok, value} -> {:ok, value}
            _ -> {:exit, :timeout}
          end

        Map.put(acc, index, result)
      end)

    await_stage(running, results, tag)
  end

  defp run_escalation(escalation) do
    escalation.()
  rescue
    e ->
      Logger.warning("Decision hook escalation raised: #{Exception.message(e)}; denying")
      :deny
  catch
    kind, reason ->
      Logger.warning("Decision hook escalation #{kind}: #{inspect(reason)}; denying")
      :deny
  end

  # Escalations from tasks that were killed before theirs was served.
  defp flush_escalations(tag) do
    receive do
      {^tag, _from, _escalation} -> flush_escalations(tag)
    after
      0 -> :ok
    end
  end

  def approval_decision(call, tools, agent, ctx) do
    call_id = ToolCall.field(call, :id)
    cleaned_name = ToolCall.clean_name(ToolCall.field(call, :name))

    tool =
      tools
      |> find_tool(cleaned_name)
      |> Permissions.enforce_approval(agent.permissions)

    case check_tool_approval(tool, call, ctx) do
      :reject ->
        Logger.info("Tool '#{cleaned_name}' rejected by approval handler")

        {:done,
         Message.tool(call_id, "Tool call was rejected by approval handler.", name: cleaned_name),
         short_circuit(:approval_rejected)}

      {:edit, new_args} ->
        Logger.debug("Tool '#{cleaned_name}' arguments edited by approval handler")
        {:execute, ToolCall.put_field(call, :arguments, new_args), :edited}

      :approve ->
        approval =
          if match?(%Tool{requires_approval: true}, tool), do: :approved, else: :not_required

        {:execute, call, approval}
    end
  end

  # Post-execution stage for one tool call: post_tool_use hook (may modify the
  # result), on_tool_response callback, behaviour :after_tool, and the tool's
  # context update. Shared by both modes; the parallel path applies it in
  # original call order after the fan-out.
  #
  # This is also the only stage on the tool path that holds a
  # `%Nous.Agent.Context{}`, and therefore the only place a `:log_event`
  # operation can reach a session log.
  def record_tool_result(call, result_msg, context_update, tools, behaviour, agent, acc_ctx) do
    call_name = ToolCall.field(call, :name)
    call_id = ToolCall.field(call, :id)
    call_arguments = ToolCall.field(call, :arguments)
    cleaned_name = ToolCall.clean_name(call_name)

    hook_payload = %{
      tool_name: cleaned_name,
      tool_id: call_id,
      arguments: call_arguments,
      result: result_msg.content
    }

    hook_env = fn ->
      Hook.Decision.env(acc_ctx, agent.name, find_tool(tools, cleaned_name))
    end

    # Run post_tool_use hooks (can modify result)
    result_msg =
      case Hook.Runner.run(acc_ctx.hook_registry, :post_tool_use, hook_payload, hook_env) do
        {:modify, %{result: new_result}} ->
          Message.tool(call_id, new_result, name: cleaned_name)

        _ ->
          result_msg
      end

    Callbacks.execute(acc_ctx, :on_tool_response, %{
      id: call_id,
      name: call_name,
      result: result_msg.content
    })

    acc_ctx =
      Behaviour.call(
        behaviour,
        :after_tool,
        [agent, call, result_msg.content, acc_ctx],
        acc_ctx
      )

    acc_ctx = apply_tool_context_update(acc_ctx, context_update)

    {result_msg, acc_ctx}
  end

  # Apply a tool's context update to the accumulating agent context.
  #
  # Two shapes arrive here: a `%ContextUpdate{}` from a structured tool return,
  # and a plain deps map from the legacy `__update_context__` path (or `%{}`
  # from a tool, timeout or crash that updated nothing).
  #
  # The struct clause MUST stay first. A struct is a map, so an `is_map/1`
  # clause above it would swallow every `%ContextUpdate{}` and silently drop
  # its events — the exact failure mode this change exists to remove.
  defp apply_tool_context_update(acc_ctx, %ContextUpdate{} = update) do
    # One reducer for the operation list — `ContextUpdate.to_deps/1` — so this
    # cannot drift from `ContextUpdate.apply/2` the way a second fold here did.
    acc_ctx
    |> merge_tool_deps(ContextUpdate.to_deps(update))
    |> log_tool_events(ContextUpdate.log_events(update))
  end

  defp apply_tool_context_update(acc_ctx, deps) when is_map(deps) do
    merge_tool_deps(acc_ctx, deps)
  end

  # Deps merge exactly as before: the update is folded from an EMPTY map and
  # the result merged over the context. Folding from `acc_ctx.deps` instead
  # (what `ContextUpdate.apply/2` does) would quietly redefine `:append` and
  # `:delete` for every tool already shipping, so that stays a separate
  # decision from this one.
  defp merge_tool_deps(acc_ctx, deps) when map_size(deps) == 0, do: acc_ctx

  defp merge_tool_deps(acc_ctx, deps) do
    Logger.debug("Merging context updates: #{inspect(Map.keys(deps))}")
    Context.merge_deps(acc_ctx, deps)
  end

  # Bookkeeping events, in the order the tool added them. `Context.log_event/3`
  # projects them to no message, so an auditable side effect is recorded
  # without entering the model's history — and it refuses surface types, so a
  # tool cannot use this to write into the transcript.
  defp log_tool_events(acc_ctx, events) do
    Enum.reduce(events, acc_ctx, fn {type, data}, ctx ->
      Context.log_event(ctx, type, data)
    end)
  end

  # Collect through the same path for streaming and the iteration loop. Check
  # names after before_request, since a plugin can add tools dynamically.
  def catalog(agent, behaviour, ctx) do
    tools =
      behaviour.get_tools(agent) ++
        Nous.Plugin.collect_tools(agent.plugins, agent, ctx) ++
        Nous.MCP.Runtime.tools(ctx.mcp_runtime)

    {ctx, tools} = Nous.Plugin.run_before_request(agent.plugins, agent, ctx, tools)

    if agent.validate_tool_names or map_size(ctx.mcp_grants) > 0 do
      names = Enum.map(tools, & &1.name)

      names =
        case CodeMode.resolve(agent) do
          :code ->
            [CodeMode.run_code_name() | names]

          :both ->
            if CodeMode.runtime_configured?(), do: [CodeMode.run_code_name() | names], else: names

          :native ->
            names
        end

      case first_duplicate(names) do
        nil -> {:ok, ctx, tools}
        duplicate -> {:error, {:duplicate_tool, duplicate}}
      end
    else
      {:ok, ctx, tools}
    end
  end

  defp first_duplicate(names) do
    names
    |> Enum.reduce_while(MapSet.new(), fn name, seen ->
      if MapSet.member?(seen, name) do
        {:halt, name}
      else
        {:cont, MapSet.put(seen, name)}
      end
    end)
    |> case do
      %MapSet{} -> nil
      duplicate -> duplicate
    end
  end

  # The tool set one model request may see, in two layers and deliberately in
  # this order:
  #
  #   1. the permission policy removes blocked tools, so the model never sees
  #      (and therefore cannot call) something it is not allowed to run;
  #   2. Code Mode injects `run_code` AFTER that filter.
  #
  # Injecting second is the point: `run_code` is Code Mode's only entry point,
  # and a restriction that deleted it would not restrict the agent, it would
  # mute it — a deny-all policy would leave a `mode: :code` agent with no tools
  # at all and no way to say so. It is not a hole either: `run_code` still
  # dispatches through the whole pipeline (hooks, approval, permission
  # plugins), so a guard can inspect the program text before it runs, and every
  # tool the program itself calls is filtered by the same policy through
  # `Nous.CodeMode.bindings/4`.
  #
  # Returns `{visible_tools, blocked_tool_names}`; the blocked names go on the
  # model span (`[:nous, :agent, :model, :start]`), since a blocked tool
  # otherwise leaves no trace at all.
  def visible_tools(agent, tools) do
    {granted, blocked} =
      case agent.permissions do
        nil -> {tools, []}
        policy -> Permissions.partition_tools(policy, tools)
      end

    visible =
      CodeMode.visible_tools(CodeMode.resolve(agent), tools, granted, policy: agent.permissions)

    {visible, Enum.map(blocked, & &1.name)}
  end

  # The policy filter itself lives in Nous.Permissions (nil-tolerant); what
  # stays here is only the composition with Code Mode's injection above.

  # Under `mode: :code` the model was shown exactly one tool, so a call to any
  # other one can only fail. Refusing it here — before the pre_tool_use hook —
  # keeps guards from being asked to approve a call that cannot execute.
  defp code_mode_denial(call_id, cleaned_name) do
    Logger.info("Tool '#{cleaned_name}' is not callable directly under code mode")

    Message.tool(call_id, CodeMode.collapse_message(cleaned_name), name: cleaned_name)
  end

  # Check if a tool call requires approval and invoke the handler.
  #
  # Default-deny: a tool with `requires_approval: true` but no
  # `ctx.approval_handler` is REJECTED, not approved. The previous behaviour
  # auto-approved in this case, which made the requires_approval flag a
  # silent no-op for the default Agent setup - one prompt-injected document
  # away from RCE on tools like Bash/FileWrite. The handler's answer is
  # interpreted by `Nous.Permissions.consult_handler/2`, the same place
  # `Nous.ToolExecutor` uses, so the two gates cannot drift.
  def check_tool_approval(nil, _call, _ctx), do: :approve

  def check_tool_approval(%Tool{requires_approval: true} = tool, call, %Context{
        approval_handler: handler
      })
      when is_function(handler, 1) do
    Permissions.consult_handler(handler, %{
      name: ToolCall.field(call, :name),
      id: ToolCall.field(call, :id),
      arguments: ToolCall.field(call, :arguments),
      tool: tool
    })
  end

  def check_tool_approval(%Tool{requires_approval: true} = tool, call, _ctx) do
    Logger.warning(
      "Tool '#{tool.name}' has requires_approval: true but no :approval_handler is configured " <>
        "in ctx. Rejecting call (id=#{inspect(ToolCall.field(call, :id))}). " <>
        "Wire an approval_handler to allow these tools."
    )

    :reject
  end

  def check_tool_approval(_tool, _call, _ctx), do: :approve
end
