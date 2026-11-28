defmodule Nous.ToolExecutor do
  @moduledoc """
  Executes tool functions with retry logic, timeout handling, and error handling.

  The ToolExecutor is responsible for:
  - Calling tool functions with the correct arguments
  - Managing the RunContext
  - Implementing retry logic on failures
  - Handling timeouts
  - Processing ContextUpdate returns
  - Logging execution

  ## Telemetry & sensitive data

  The `[:nous, :tool, :execute, :exception]` event carries the raw `:reason`
  (the exception/exit term) and full `:stacktrace` in its metadata so local
  handlers can debug failures. A tool that fails while holding a secret (an API
  key in an error message, a token in a struct field) can therefore surface
  that secret in the event. This is safe for in-process handlers but **any
  subscriber that forwards these events off-box (Sentry, Honeycomb, log
  shippers) MUST scrub `:reason`/`:stacktrace` first.** The emitter intentionally
  does not redact, to preserve debuggability for trusted handlers. The same
  rule covers the runner's `[:nous, :agent, :tool_call, *]` events, which carry
  the call's `arguments` and `result` (see `Nous.Telemetry`).

  Inside an agent run every executor event also carries the run correlation
  keys, including the call's `tool_call_id`. A tool with a `timeout` runs in a
  separate process that inherits the caller's `$callers` chain and the run's
  telemetry scope, so a nested agent run (or a process-scoped
  `Nous.ModelDispatcher.put_dispatcher/1` stub) behaves as it would without one.
  """

  alias Nous.{Errors, Permissions, RunContext, Tool}
  alias Nous.Telemetry.RunScope
  alias Nous.Tool.{ContextUpdate, Validator}

  require Logger

  @type execute_result ::
          {:ok, any()}
          | {:ok, any(), ContextUpdate.t()}
          | {:error, term()}

  @doc """
  Execute a tool with the given arguments.

  Automatically handles:
  - Passing RunContext to tools that need it
  - Retrying on failure (up to tool.retries times), except on timeout
  - Timeout enforcement (if tool.timeout is set), which is terminal: a killed
    tool may have already had half its side effects, so it is never re-run
  - ContextUpdate extraction from tool results
  - Error wrapping and logging

  ## Return Values

  - `{:ok, result}` - Tool executed successfully
  - `{:ok, result, context_update}` - Tool executed and wants to update context
  - `{:error, reason}` - Tool failed after all retries, or the tool requires
    approval and the context could not supply it

  ## Approval

  A tool with `requires_approval: true` is REJECTED unless the context either
  carries an `:approval_handler` that approves it, or is flagged
  `approval_gated?: true` by a caller that already ran its own approval
  pipeline. `Nous.AgentRunner` sets that flag; other entry points do not.

  ## Examples

      ctx = RunContext.new(%{database: MyApp.DB})
      arguments = %{"query" => "elixir"}

      case ToolExecutor.execute(tool, arguments, ctx) do
        {:ok, result} ->
          # Tool executed successfully
          result

        {:ok, result, context_update} ->
          # Tool executed and wants to update context
          new_ctx = ContextUpdate.apply_to_run_context(context_update, ctx)
          {result, new_ctx}

        {:error, reason} ->
          # Tool failed after all retries
          handle_error(reason)
      end

  """
  @spec execute(Tool.t(), map(), RunContext.t()) :: execute_result()
  def execute(%Tool{} = tool, arguments, %RunContext{} = ctx) do
    Logger.debug(
      "Executing tool '#{tool.name}' (retries: #{tool.retries}, takes_ctx: #{tool.takes_ctx}, timeout: #{tool.timeout}ms)"
    )

    with :ok <- Nous.MCP.Runtime.status(ctx.mcp_runtime),
         {:ok, arguments} <- check_approval(tool, arguments, ctx),
         :ok <- maybe_validate(tool, arguments) do
      result = do_execute(tool, arguments, ctx, 0)
      Nous.MCP.Runtime.record(tool, result, ctx.mcp_runtime)
    end
  end

  # Structural default-deny for approval-gated tools.
  #
  # `Nous.AgentRunner` runs the full approval + permission-policy pipeline
  # (ToolExecution.check_tool_approval/3) before a call reaches here and marks
  # the context `approval_gated?: true`, so we must not prompt twice. Every
  # OTHER entry point — `Nous.LLM`'s tool loop, `Nous.Workflow` `:tool_step`,
  # and any direct `ToolExecutor.execute/3` call — used to arrive with no gate
  # at all, which made `requires_approval` only as strong as each caller's
  # memory and left Bash/FileWrite/FileEdit reachable unattended under prompt
  # injection. Enforcing here makes the guarantee structural instead of
  # positional.
  defp check_approval(%Tool{requires_approval: false}, arguments, _ctx), do: {:ok, arguments}

  defp check_approval(_tool, arguments, %RunContext{approval_gated?: true}), do: {:ok, arguments}

  defp check_approval(%Tool{} = tool, arguments, %RunContext{approval_handler: handler})
       when is_function(handler, 1) do
    # Same payload shape the runner hands its handler, so one handler serves
    # both paths. `:id` is nil here: a provider tool-call id only exists inside
    # the runner loop.
    info = %{name: tool.name, id: nil, arguments: arguments, tool: tool}

    case Permissions.consult_handler(handler, info) do
      :approve ->
        {:ok, arguments}

      {:edit, new_args} ->
        {:ok, new_args}

      :reject ->
        {:error,
         Errors.ToolError.exception(
           tool_name: tool.name,
           message: "Tool call '#{tool.name}' was rejected by the approval handler."
         )}
    end
  end

  defp check_approval(%Tool{} = tool, _arguments, %RunContext{}) do
    Logger.warning(
      "Tool '#{tool.name}' has requires_approval: true but the RunContext has no " <>
        ":approval_handler and is not marked approval_gated?. Rejecting. Run this tool " <>
        "through Nous.run/3, or pass approval_handler: fun when building the context."
    )

    {:error,
     Errors.ToolError.exception(
       tool_name: tool.name,
       message:
         "Tool '#{tool.name}' requires approval but no approval handler is configured. " <>
           "Wire an :approval_handler to allow it."
     )}
  end

  # Validate arguments against tool.parameters JSON schema when tool.validate_args is true.
  # Returns :ok or {:error, %Errors.ToolError{}} so the LLM gets a structured "missing field" message.
  defp maybe_validate(%Tool{validate_args: false}, _arguments), do: :ok
  defp maybe_validate(%Tool{parameters: nil}, _arguments), do: :ok
  defp maybe_validate(%Tool{parameters: params}, _arguments) when params == %{}, do: :ok

  defp maybe_validate(%Tool{} = tool, arguments) when is_map(arguments) do
    case Validator.validate(arguments, tool.parameters) do
      {:ok, _} ->
        :ok

      {:error, validation_error} ->
        message =
          "Invalid arguments for '#{tool.name}': #{Validator.format_error(validation_error)}"

        Logger.debug(message)

        {:error,
         Errors.ToolError.exception(
           message: message,
           tool_name: tool.name,
           attempt: 1,
           original_error: validation_error
         )}
    end
  end

  defp maybe_validate(_tool, _arguments), do: :ok

  # Private recursive function that implements retry logic
  defp do_execute(tool, arguments, ctx, attempt) do
    start_time = System.monotonic_time()

    # Emit start event
    :telemetry.execute(
      [:nous, :tool, :execute, :start],
      %{system_time: System.system_time(), monotonic_time: start_time},
      RunScope.merge(%{
        tool_name: tool.name,
        tool_module: tool.module,
        attempt: attempt + 1,
        max_retries: tool.retries + 1,
        has_timeout: not is_nil(tool.timeout)
      })
    )

    try do
      # Execute the tool function with optional timeout
      result = execute_with_timeout(tool, arguments, ctx)

      duration = System.monotonic_time() - start_time
      duration_ms = System.convert_time_unit(duration, :native, :millisecond)

      if attempt > 0 do
        Logger.info(
          "Tool '#{tool.name}' succeeded on retry attempt #{attempt + 1} (#{duration_ms}ms)"
        )
      else
        Logger.debug("Tool '#{tool.name}' completed in #{duration_ms}ms")
      end

      # Emit success event
      :telemetry.execute(
        [:nous, :tool, :execute, :stop],
        %{duration: duration},
        RunScope.merge(%{
          tool_name: tool.name,
          attempt: attempt + 1,
          success: true
        })
      )

      # Normalize result to handle ContextUpdate
      normalize_result(result)
    rescue
      # A timeout is TERMINAL, never retried. `execute_with_timeout/3` kills the
      # tool process mid-flight and then raises, so the executor cannot know how
      # much of the work already landed. Retrying it (the generic clause below
      # does, `retries` defaults to 1) turned one human approval of a
      # side-effecting `bash` call into two executions of it — a `git push` or a
      # payment POST run once part-way and then again. Wrongly repeating side
      # effects is the expensive failure; wrongly refusing to costs one visible
      # error the caller can act on and retry deliberately.
      _timeout in Errors.ToolTimeout ->
        handle_timeout(tool, attempt, start_time)

      error ->
        handle_execution_error(tool, arguments, ctx, attempt, start_time, error, __STACKTRACE__)
    catch
      :exit, {:timeout, _} ->
        handle_timeout(tool, attempt, start_time)

      # A tool that throws or exits (e.g. a GenServer.call to a dead/overloaded
      # server -> exit {:noproc/:timeout, _}, or a bare throw) is neither an
      # exception nor the specific timeout exit above. Without this clause it
      # propagated uncaught and crashed the whole agent run instead of becoming
      # a retryable {:error, _}.
      kind, reason ->
        handle_caught(tool, arguments, ctx, attempt, start_time, kind, reason, __STACKTRACE__)
    end
  end

  # Normalize a non-exception throw/exit into the same retry + ToolError flow as
  # raised exceptions.
  defp handle_caught(tool, arguments, ctx, attempt, start_time, kind, reason, stacktrace) do
    duration = System.monotonic_time() - start_time
    duration_ms = System.convert_time_unit(duration, :native, :millisecond)

    :telemetry.execute(
      [:nous, :tool, :execute, :exception],
      %{duration: duration},
      RunScope.merge(%{
        tool_name: tool.name,
        attempt: attempt + 1,
        will_retry: attempt < tool.retries,
        kind: kind,
        reason: reason,
        stacktrace: stacktrace
      })
    )

    if attempt < tool.retries do
      Logger.warning(
        "Tool '#{tool.name}' #{kind} (attempt #{attempt + 1}/#{tool.retries + 1}), will retry: " <>
          "#{inspect(reason)} (#{duration_ms}ms)"
      )

      do_execute(tool, arguments, %{ctx | retry: attempt + 1}, attempt + 1)
    else
      Logger.error(
        "Tool '#{tool.name}' #{kind} after all #{tool.retries + 1} attempt(s): #{inspect(reason)}"
      )

      {:error,
       Errors.ToolError.exception(
         tool_name: tool.name,
         attempt: attempt + 1,
         original_error: {kind, reason},
         message: "Tool execution #{kind}: #{inspect(reason)}"
       )}
    end
  end

  # Execute with optional timeout
  defp execute_with_timeout(tool, arguments, ctx) do
    if tool.timeout && tool.timeout > 0 do
      # Use spawn + monitor instead of Task.async to avoid linking
      # This prevents exceptions from propagating to the caller
      caller = self()
      ref = make_ref()

      # A bare spawn records no `$callers`, so copy the chain (and the run's
      # telemetry scope) into the tool process by hand: process-scoped seams
      # (`Nous.ModelDispatcher.put_dispatcher/1`) and a nested agent run's
      # parent ids then resolve inside the tool exactly as they would without
      # a timeout.
      callers = [caller | Process.get(:"$callers", [])]
      scope = RunScope.current()

      {pid, monitor_ref} =
        spawn_monitor(fn ->
          Process.put(:"$callers", callers)

          try do
            result =
              RunScope.with_scope(scope, fn -> apply_tool_function(tool, arguments, ctx) end)

            send(caller, {ref, {:ok, result}})
          rescue
            e ->
              send(caller, {ref, {:exception, e, __STACKTRACE__}})
          catch
            kind, reason ->
              send(caller, {ref, {:caught, kind, reason, __STACKTRACE__}})
          end
        end)

      receive do
        {^ref, {:ok, result}} ->
          Process.demonitor(monitor_ref, [:flush])
          result

        {^ref, {:exception, exception, stacktrace}} ->
          Process.demonitor(monitor_ref, [:flush])
          reraise exception, stacktrace

        {^ref, {:caught, kind, reason, stacktrace}} ->
          Process.demonitor(monitor_ref, [:flush])
          :erlang.raise(kind, reason, stacktrace)

        {:DOWN, ^monitor_ref, :process, ^pid, reason} ->
          # Process died unexpectedly
          raise "Tool execution process died: #{inspect(reason)}"
      after
        tool.timeout ->
          # Timeout - kill the process
          Process.demonitor(monitor_ref, [:flush])
          Process.exit(pid, :kill)

          # L-6: drain any straggler {ref, _} message the tool process may
          # have sent in the milliseconds before the timeout fired. Without
          # this drain, a heavily-reused calling process accumulates one
          # mailbox entry per timeout that nothing ever selectively-receives.
          receive do
            {^ref, _} -> :ok
          after
            0 -> :ok
          end

          # Emit timeout event
          :telemetry.execute(
            [:nous, :tool, :timeout],
            %{timeout: tool.timeout},
            RunScope.merge(%{tool_name: tool.name})
          )

          raise Errors.ToolTimeout.exception(
                  tool_name: tool.name,
                  timeout: tool.timeout
                )
      end
    else
      # No timeout, execute directly
      apply_tool_function(tool, arguments, ctx)
    end
  end

  # The single exit for both timeout paths — the `:exit, {:timeout, _}` a tool
  # propagates from a dead-server call, and the `ToolTimeout` our own deadline
  # raises. Neither retries; see the rescue clause in do_execute/4.
  defp handle_timeout(tool, attempt, start_time) do
    duration = System.monotonic_time() - start_time

    :telemetry.execute(
      [:nous, :tool, :execute, :exception],
      %{duration: duration},
      RunScope.merge(%{
        tool_name: tool.name,
        attempt: attempt + 1,
        will_retry: false,
        kind: :timeout,
        reason: :timeout
      })
    )

    {:error,
     Errors.ToolTimeout.exception(
       tool_name: tool.name,
       timeout: tool.timeout
     )}
  end

  # Handle execution errors with retry logic
  defp handle_execution_error(tool, arguments, ctx, attempt, start_time, error, stacktrace) do
    duration = System.monotonic_time() - start_time
    duration_ms = System.convert_time_unit(duration, :native, :millisecond)

    # Emit exception event with stacktrace for better debugging
    :telemetry.execute(
      [:nous, :tool, :execute, :exception],
      %{duration: duration},
      RunScope.merge(%{
        tool_name: tool.name,
        attempt: attempt + 1,
        will_retry: attempt < tool.retries,
        kind: error.__struct__,
        reason: error,
        stacktrace: stacktrace
      })
    )

    if attempt < tool.retries do
      # Will retry
      Logger.warning("""
      Tool '#{tool.name}' failed (attempt #{attempt + 1}/#{tool.retries + 1}), will retry
        Error: #{Exception.message(error)}
        Duration: #{duration_ms}ms
      """)

      # Retry with updated context (increment retry count)
      new_ctx = %{ctx | retry: attempt + 1}
      do_execute(tool, arguments, new_ctx, attempt + 1)
    else
      # All retries exhausted
      Logger.error("""
      Tool '#{tool.name}' failed after all #{tool.retries + 1} attempt(s)
        Error: #{Exception.message(error)}
        Error type: #{inspect(error.__struct__)}
        Total duration: #{duration_ms}ms
      """)

      wrapped_error =
        Errors.ToolError.exception(
          tool_name: tool.name,
          attempt: attempt + 1,
          original_error: error,
          message: "Tool execution failed: #{Exception.message(error)}"
        )

      {:error, wrapped_error}
    end
  end

  # Normalize tool results to handle ContextUpdate
  defp normalize_result({:ok, result, %ContextUpdate{} = update}) do
    {:ok, result, update}
  end

  defp normalize_result({:ok, result}) do
    {:ok, result}
  end

  defp normalize_result({:error, _} = error) do
    error
  end

  # Handle raw results (not wrapped in :ok/:error)
  defp normalize_result(result) do
    {:ok, result}
  end

  # Apply the tool function with correct arguments based on whether it takes context
  defp apply_tool_function(tool, arguments, ctx) do
    if tool.takes_ctx do
      # Tool expects (ctx, arguments)
      apply_with_context(tool.function, ctx, arguments)
    else
      # Tool expects just arguments
      apply_without_context(tool.function, arguments)
    end
  end

  defp apply_with_context(fun, ctx, args) when is_map(args) do
    # Always pass the full args map to the function
    # Let the function handle pattern matching
    fun.(ctx, args)
  end

  defp apply_without_context(fun, args) when is_map(args) do
    # Always pass the full args map
    fun.(args)
  end
end
