defmodule Nous.Plugins.SubAgent do
  @moduledoc """
  Plugin that enables agents to delegate tasks to specialized sub-agents.

  Provides two tools:

    - `delegate_task` — run a single sub-agent for one task (sequential)
    - `spawn_agents` — run multiple sub-agents in parallel via `Task.Supervisor`

  ## Usage

      agent = Nous.new("openai:gpt-4o-mini", plugins: [Nous.Plugins.SubAgent])
      Nous.run(agent, "Research and implement an OTP supervisor.",
        deps: %{
          sub_agent_templates: %{
            "researcher" => Nous.new("openai:gpt-4o-mini",
              instructions: "You are a research specialist. Find accurate information."
            ),
            "coder" => Nous.new("openai:gpt-4o-mini",
              instructions: "You are a coding specialist. Write clean Elixir code."
            )
          }
        }
      )

  ## Templates

  Pre-configured agent templates can be provided via `deps[:sub_agent_templates]`.
  Templates can be either `%Nous.Agent{}` structs or config maps:

      # Using Agent structs (recommended)
      "researcher" => Agent.new("openai:gpt-4o-mini", instructions: "Research specialist")

      # Using config maps (legacy)
      "researcher" => %{model: "openai:gpt-4o-mini", instructions: "Research specialist"}

  Both `delegate_task` and `spawn_agents` can reference templates by name or
  provide inline model/instructions for ad-hoc sub-agents.

  A sub-agent runs with its template's `Nous.Profile` only: an `%Agent{}`
  template built with `profile:` keeps it, and a config map accepts
  `:profile` (a `%Nous.Profile{}`; one that does not apply to the template
  fails the delegation with an error result). The parent's profile is never
  inherited: its components name the parent's instructions and tools.

  ## Parallel Configuration

  Configure concurrency and timeout for `spawn_agents` via `deps`:

    - `:parallel_max_concurrency` — max concurrent sub-agents (default: 5)
    - `:parallel_timeout` — per-task timeout in ms (default: 120_000)

  ## Bounds on what the model may spawn

  The tool arguments are LLM-controlled, so three limits bound them. All three
  are read from `deps`, inherit across delegation like confinement (a nested
  sub-agent cannot loosen them), and refuse rather than silently adjust:

    - `:sub_agent_allowed_models` — model strings an inline `model` argument
      may name (templates are developer-configured and are not checked).
      Default: the parent agent's own model only. A model outside the list is
      rejected with a tool error, never substituted.
    - `:sub_agent_max_tasks` — most tasks one `spawn_agents` call may carry
      (default: 10). An over-cap call is rejected whole, not truncated.
    - `:sub_agent_max_depth` — how deep delegation may nest (default: 2: the
      root agent may delegate, its sub-agent may delegate once more, and that
      sub-sub-agent may not). The current depth travels as `:sub_agent_depth`.

  ## Deps Propagation

  Two different things travel from parent to sub-agent, with opposite defaults:

  **Data deps** (database handles, API keys, signed URLs, ...) are forwarded
  ONLY on explicit opt-in. Sub-agent prompts are LLM-controlled and any tool
  the sub-agent can call has access to its `ctx.deps` — so secrets placed in
  the parent's deps would otherwise be one prompt-injected sub-agent task away
  from exfiltration. Opt in by listing the keys to share, or request
  "everything except plugin internals" via the `:all` shortcut:

      deps: %{
        sub_agent_templates: %{...},
        database: MyApp.Repo,
        api_key: "sk-...",
        # Pick one:
        sub_agent_shared_deps: [:database]   # share only :database
        # sub_agent_shared_deps: :all        # share everything except internals
      }

  **Confinement and execution policy** ALWAYS inherit, regardless of
  `:sub_agent_shared_deps`: the parent's `:workspace_root` and `:session_id`
  deps, its effective sandbox policy, its permission policy, and its approval
  handler all travel to every sub-agent. Withholding them would not protect a
  secret — it would silently *widen* what a delegated agent may do (e.g.
  re-rooting `PathGuard` at `File.cwd!()` or dropping the approval gate). A
  sub-agent template may *narrow* the inherited sandbox/permissions, never
  widen them.

  Two boundaries of that inheritance to know about: **hooks do not inherit** —
  a sub-agent runs only the hooks its own template declares, so an operator's
  `:pre_tool_use` guard on the parent does not gate delegated tool calls (deny
  tools via `:permissions`, which does inherit, when that matters). And a
  parent with *no* policy at all (`sandbox`/`permissions` unset, no approval
  handler) delegates the same unbounded capability set it has itself —
  inheritance bounds sub-agents by the parent's policy, it does not invent one.

  The one exception to "hooks do not inherit" is `Nous.Plugins.DecisionGuard`:
  its `:decision_guard_config` dep is execution policy, so it travels as
  confinement (no `:sub_agent_shared_deps` value can withhold or replace it),
  and every sub-agent runs with `Nous.Plugins.DecisionGuard` added to its
  plugins. The accepted limitation: a template cannot change that config (a
  template carries no deps). It can only *add* hooks of its own, such as a
  stricter `:decision` hook, and those tightenings do not reach the
  sub-agent's own sub-agents, which inherit the original config only.

  > **Security note:** prior to v0.14.4 the default was the equivalent of
  > `:all`. Upgrading is a behaviour change: if your existing sub-agent flows
  > relied on inheriting parent deps, set `sub_agent_shared_deps: :all` to
  > restore the old behaviour.
  """

  @behaviour Nous.Plugin

  alias Nous.{Agent, Tool}

  require Logger

  @default_max_concurrency 5
  @default_timeout 120_000
  @default_max_tasks 10
  @default_max_depth 2

  @plugin_internal_keys [
    :sub_agent_templates,
    :sub_agent_shared_deps,
    :parallel_max_concurrency,
    :parallel_timeout,
    :__sub_agent_pubsub__,
    :__sub_agent_pubsub_topic__,
    :__sub_agent_parent_model__,
    # Injected by Nous.AgentServer: a live closure over the server pid and
    # generation that hands out queued operator steering messages. Forwarding
    # it under `:all` would let a sub-agent consume the operator's steering
    # intended for the parent run.
    :claim_inbox,
    # DecisionGuard's "checked up to here" marker belongs to the parent's log.
    :decision_guard_checked
  ]

  # Confinement deps are execution policy, not data: a sub-agent must stay
  # inside the parent's workspace and session no matter which data deps the
  # developer opts into sharing. These keys ALWAYS travel across delegation,
  # and the spawn bounds travel with them so a nested sub-agent runs under
  # the same allow-list, task cap and depth ceiling as its parent.
  @confinement_keys [
    :workspace_root,
    :session_id,
    :sub_agent_allowed_models,
    :sub_agent_max_tasks,
    :sub_agent_max_depth,
    # DecisionGuard policy is execution policy: a child must run under the
    # parent's guard, and no shared-deps choice may swap in a looser one.
    :decision_guard_config
  ]

  # ===========================================================================
  # Plugin callbacks
  # ===========================================================================

  @impl true
  def init(agent, ctx) do
    templates = ctx.deps[:sub_agent_templates] || %{}

    deps =
      ctx.deps
      |> Map.put_new(:sub_agent_templates, templates)
      |> Map.put(:__sub_agent_pubsub__, ctx.pubsub)
      |> Map.put(:__sub_agent_pubsub_topic__, ctx.pubsub_topic)
      |> Map.put(:__sub_agent_parent_model__, model_string(agent.model))

    %{ctx | deps: deps}
  end

  defp model_string(%Nous.Model{provider: provider, model: model}), do: "#{provider}:#{model}"
  defp model_string(_), do: nil

  @impl true
  def tools(_agent, _ctx) do
    [delegate_task_tool(), spawn_agents_tool()]
  end

  @impl true
  def system_prompt(_agent, ctx) do
    templates = ctx.deps[:sub_agent_templates] || %{}

    template_list =
      case Map.keys(templates) do
        [] -> "No templates configured. Use inline model and instructions for each task."
        names -> "Available templates: #{Enum.join(names, ", ")}"
      end

    """
    ## Sub-Agents

    You have two tools for delegating work to sub-agents:

    - `delegate_task` — run a single sub-agent for a focused task
    - `spawn_agents` — run multiple sub-agents in parallel

    #{template_list}

    ### When to use `delegate_task`
    - A single task that needs specialized handling
    - Sequential delegation where one result informs the next

    ### When to use `spawn_agents`
    - Researching multiple topics simultaneously
    - Analyzing different parts of a codebase in parallel
    - Generating content for separate sections at once
    - Any set of tasks where one result doesn't depend on another

    ### When NOT to use sub-agents
    - A single focused question you can answer directly
    - Tasks that share state or need to coordinate with each other

    ### Writing good sub-agent prompts
    Each sub-agent starts fresh with zero context. Include everything it needs:
    - What specifically to do
    - Any constraints (length, format, focus area)
    - Relevant background the sub-agent won't have
    """
  end

  # ===========================================================================
  # Tool definitions
  # ===========================================================================

  defp delegate_task_tool do
    %Tool{
      name: "delegate_task",
      description: """
      Delegate a task to a specialized sub-agent. The sub-agent runs independently \
      with its own context and returns a result. Use this when a task requires \
      specialized expertise or should be handled separately.
      """,
      parameters: %{
        "type" => "object",
        "properties" => %{
          "task" => %{
            "type" => "string",
            "description" => "The task description/prompt for the sub-agent"
          },
          "template" => %{
            "type" => "string",
            "description" =>
              "Name of a pre-configured agent template (e.g., 'researcher', 'coder')"
          },
          "model" => %{
            "type" => "string",
            "description" =>
              "Model string for inline agent config (e.g., 'openai:gpt-4o-mini'). Used when no template is specified."
          },
          "instructions" => %{
            "type" => "string",
            "description" =>
              "Instructions for inline agent config. Used when no template is specified."
          }
        },
        "required" => ["task"]
      },
      function: &__MODULE__.delegate_task/2,
      takes_ctx: true
    }
  end

  defp spawn_agents_tool do
    %Tool{
      name: "spawn_agents",
      description: """
      Spawn multiple sub-agents to work on tasks in parallel. Each sub-agent \
      runs independently with its own context and returns a result. Use this \
      when you have multiple independent tasks that can be worked on simultaneously, \
      such as researching different topics, analyzing separate modules, or \
      generating content for different sections.

      Each task in the array runs as a separate agent concurrently. Results are \
      collected and returned together once all tasks complete.
      """,
      parameters: %{
        "type" => "object",
        "properties" => %{
          "tasks" => %{
            "type" => "array",
            "description" =>
              "List of tasks to run in parallel. Each task spawns a separate sub-agent.",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "task" => %{
                  "type" => "string",
                  "description" => "The task description/prompt for this sub-agent"
                },
                "template" => %{
                  "type" => "string",
                  "description" =>
                    "Name of a pre-configured agent template (e.g., 'researcher', 'coder')"
                },
                "model" => %{
                  "type" => "string",
                  "description" =>
                    "Model for inline config (e.g., 'openai:gpt-4o-mini'). Used when no template."
                },
                "instructions" => %{
                  "type" => "string",
                  "description" =>
                    "Instructions for inline config. Used when no template is specified."
                }
              },
              "required" => ["task"]
            }
          }
        },
        "required" => ["tasks"]
      },
      function: &__MODULE__.spawn_agents/2,
      takes_ctx: true
    }
  end

  # ===========================================================================
  # delegate_task — single sub-agent
  # ===========================================================================

  @doc false
  def delegate_task(ctx, args) do
    task = Map.fetch!(args, "task")
    template_name = Map.get(args, "template")

    with :ok <- check_depth(ctx),
         {:ok, agent} <- resolve_agent(ctx, template_name, args),
         {:ok, result} <- run_sub_agent(agent, task, ctx, nil, template_name) do
      %{
        success: true,
        result: result.output,
        tokens_used: result.tokens_used,
        iterations: result.iterations
      }
    else
      {:error, {:mcp, _, _}} = interrupt -> interrupt
      {:error, reason} -> %{success: false, error: reason}
    end
  end

  # ===========================================================================
  # spawn_agents — parallel sub-agents
  # ===========================================================================

  @doc false
  def spawn_agents(ctx, %{"tasks" => tasks}) when is_list(tasks) do
    with :ok <- check_depth(ctx),
         :ok <- check_task_count(ctx, tasks) do
      run_parallel(ctx, tasks)
    else
      {:error, reason} -> %{success: false, error: reason}
    end
  end

  def spawn_agents(_ctx, _args) do
    %{success: false, error: "Missing required 'tasks' array"}
  end

  defp run_parallel(ctx, tasks) do
    max_concurrency = ctx.deps[:parallel_max_concurrency] || @default_max_concurrency
    timeout = ctx.deps[:parallel_timeout] || @default_timeout
    task_count = length(tasks)

    Logger.info(
      "Spawning #{task_count} parallel sub-agents (max_concurrency: #{max_concurrency})"
    )

    results =
      Nous.TaskSupervisor
      |> Task.Supervisor.async_stream_nolink(
        Enum.with_index(tasks),
        # Bound to this tool call's telemetry scope, so every child run links
        # back to the call that spawned it.
        Nous.Telemetry.RunScope.bind(fn {task_spec, index} ->
          run_parallel_task(ctx, task_spec, index)
        end),
        max_concurrency: max_concurrency,
        timeout: timeout,
        on_timeout: :kill_task
      )
      |> Enum.zip(tasks)
      |> Enum.map(fn {stream_result, task_spec} ->
        format_parallel_result(stream_result, task_spec)
      end)

    case Enum.find(results, &match?(%{error: {:mcp, _, _}}, &1)) do
      %{error: reason} -> {:error, reason}
      nil -> parallel_summary(results, task_count)
    end
  end

  defp parallel_summary(results, task_count) do
    succeeded = Enum.count(results, & &1.success)
    failed = task_count - succeeded

    Logger.info("Parallel sub-agents complete: #{succeeded} succeeded, #{failed} failed")

    %{
      total: task_count,
      succeeded: succeeded,
      failed: failed,
      results: results
    }
  end

  # ===========================================================================
  # Bounds on LLM-controlled arguments
  # ===========================================================================

  # `sub_agent_depth` is how many delegations deep THIS agent already is
  # (0 = root). Delegating creates depth + 1, which must not exceed the ceiling.
  defp check_depth(ctx) do
    depth = ctx.deps[:sub_agent_depth] || 0
    max_depth = ctx.deps[:sub_agent_max_depth] || @default_max_depth

    if depth + 1 > max_depth do
      {:error,
       "Delegation refused: this agent is already #{depth} level(s) deep and " <>
         ":sub_agent_max_depth is #{max_depth}. Answer the task directly."}
    else
      :ok
    end
  end

  defp check_task_count(ctx, tasks) do
    max_tasks = ctx.deps[:sub_agent_max_tasks] || @default_max_tasks
    count = length(tasks)

    if count > max_tasks do
      {:error,
       "spawn_agents refused: #{count} tasks exceeds :sub_agent_max_tasks (#{max_tasks}). " <>
         "Split the work into at most #{max_tasks} tasks per call."}
    else
      :ok
    end
  end

  # Templates are developer-configured; only an inline `model` argument is
  # LLM-chosen and therefore checked. Default allow-list: the parent's model.
  defp check_model(ctx, model) when is_binary(model) do
    allowed =
      ctx.deps[:sub_agent_allowed_models] || List.wrap(ctx.deps[:__sub_agent_parent_model__])

    if model in allowed do
      :ok
    else
      {:error,
       "Model #{inspect(model)} is not in :sub_agent_allowed_models " <>
         "(allowed: #{inspect(allowed)}). Use one of those or a template."}
    end
  end

  defp check_model(_ctx, _model), do: {:error, "'model' must be a string."}

  # ===========================================================================
  # Shared internals
  # ===========================================================================

  @doc false
  def compute_sub_deps(parent_deps) do
    data =
      case parent_deps[:sub_agent_shared_deps] do
        keys when is_list(keys) ->
          Map.take(parent_deps, keys)

        :all ->
          # Explicit opt-in to "everything except plugin internals" - the prior
          # default. Use only when the parent deps contain no secrets, no Repo
          # handles, no signed URLs, and no tool grants you wouldn't want every
          # LLM-driven sub-agent prompt to be able to invoke.
          Map.drop(parent_deps, @plugin_internal_keys)

        nil ->
          # Default: forward no *data* deps. Sub-agents are LLM-controlled and
          # their tools can read ctx.deps; secrets in the parent's deps must not
          # leak to a sub-agent unless the developer opts in explicitly.
          %{}

        invalid ->
          raise ArgumentError,
                ":sub_agent_shared_deps must be a list of keys, :all, or nil, got: #{inspect(invalid)}"
      end

    # Confinement keys ALWAYS travel and always win: withholding
    # :workspace_root would re-root the sub-agent's PathGuard/sandbox at
    # File.cwd!(), silently WIDENING what a delegated agent may touch, and the
    # depth counter is what makes :sub_agent_max_depth enforceable at all.
    Map.merge(data, confinement(parent_deps))
  end

  defp confinement(parent_deps) do
    parent_deps
    |> Map.take(@confinement_keys)
    |> Map.put(:sub_agent_depth, (parent_deps[:sub_agent_depth] || 0) + 1)
  end

  defp resolve_agent(ctx, template_name, _args) when is_binary(template_name) do
    templates = ctx.deps[:sub_agent_templates] || %{}

    case Map.get(templates, template_name) do
      nil ->
        available = Map.keys(templates) |> Enum.join(", ")
        {:error, "Template '#{template_name}' not found. Available: #{available}"}

      %Agent{} = agent ->
        {:ok, agent}

      %{} = config ->
        agent_from_config(config)
    end
  end

  defp resolve_agent(ctx, nil, args) do
    case Map.get(args, "model") do
      nil ->
        {:error, "Either 'template' or 'model' must be provided."}

      model ->
        with :ok <- check_model(ctx, model) do
          {:ok,
           Agent.new(model,
             instructions: Map.get(args, "instructions", "Complete the given task thoroughly.")
           )}
        end
    end
  end

  # A config-map template. `:profile` (a `%Nous.Profile{}`) is the template's
  # own: a parent's profile is never handed to a child, because its
  # components address the parent's instructions and tools, not these.
  defp agent_from_config(config) do
    model = Map.get(config, :model) || Map.get(config, "model")
    instructions = Map.get(config, :instructions) || Map.get(config, "instructions", "")
    tools = Map.get(config, :tools) || Map.get(config, "tools", [])
    model_settings = Map.get(config, :model_settings) || Map.get(config, "model_settings", %{})
    profile = Map.get(config, :profile) || Map.get(config, "profile")
    mcp = Map.get(config, :mcp) || Map.get(config, "mcp") || %{}

    agent =
      Agent.new(model,
        instructions: instructions,
        tools: tools,
        mcp: mcp,
        model_settings: model_settings
      )

    case Nous.Profile.apply(profile, agent) do
      {:ok, agent} -> {:ok, agent}
      {:error, error} -> {:error, "Template profile rejected: " <> Exception.message(error)}
    end
  end

  defp run_sub_agent(agent, task, parent_ctx, index, template_name) do
    label = if index, do: "[sub-agent #{index}]", else: "[sub-agent]"
    Logger.info("#{label} Starting: #{String.slice(task, 0, 80)}")

    sub_deps = compute_sub_deps(parent_ctx.deps)
    agent = inherit_execution_policy(agent, parent_ctx)

    # Propagate PubSub with scoped topic
    parent_pubsub = parent_ctx.deps[:__sub_agent_pubsub__]
    parent_topic = parent_ctx.deps[:__sub_agent_pubsub_topic__]

    sub_suffix = if index, do: "parallel:#{index}", else: "sub"
    sub_topic = if parent_topic, do: "#{parent_topic}:#{sub_suffix}", else: nil

    run_opts = [
      deps: sub_deps,
      principal: Map.get(parent_ctx, :principal),
      max_iterations: 10,
      pubsub: parent_pubsub,
      pubsub_topic: sub_topic,
      # Map.get for the same legacy-Context tolerance as the policy reads in
      # inherit_execution_policy/2.
      approval_handler: Map.get(parent_ctx, :approval_handler)
    ]

    # The template (and spawn_agents index) label the child run: they reach
    # its `[:nous, :agent, :run, :start]`, beside the parent run and tool-call
    # ids the child reads off this scope.
    labels = %{sub_agent_template: template_name, sub_agent_index: index}

    case Nous.Telemetry.RunScope.merge_scope(labels, fn -> Agent.run(agent, task, run_opts) end) do
      {:ok, result} ->
        Logger.info("#{label} Completed successfully")

        {:ok,
         %{
           output: result.output,
           tokens_used: result.usage.total_tokens,
           iterations: result.iterations
         }}

      {:error, {:mcp, _, _} = reason} ->
        # Preserve host-actionable child failures even inside a parallel task
        # or a Code Mode program that catches its delegate's returned error.
        Nous.MCP.Runtime.interrupt(Map.get(parent_ctx, :mcp_runtime), reason)

      {:error, error} ->
        error_msg = if is_exception(error), do: Exception.message(error), else: inspect(error)
        Logger.warning("#{label} Failed: #{error_msg}")
        {:error, error_msg}
    end
  rescue
    e ->
      label = if index, do: "[sub-agent #{index}]", else: "[sub-agent]"
      Logger.error("#{label} Crashed: #{Exception.message(e)}")
      {:error, "Sub-agent execution failed: #{Exception.message(e)}"}
  end

  # Execution policy inherits across delegation even though data deps do not:
  # the parent's confinement must bound everything a sub-agent can do. A
  # template (or inline config) may only *narrow* policy, never widen it —
  # parent-effective policy wins unless the template's is stricter.
  # `parent_ctx` is a `Nous.RunContext` in production (the tool executor builds
  # it with the parent's effective sandbox/permissions attached). Direct/legacy
  # callers may pass a bare `Nous.Agent.Context`, which has no policy fields —
  # treat missing as unset rather than crashing.
  defp inherit_execution_policy(agent, parent_ctx) do
    parent_permissions = Map.get(parent_ctx, :permissions)

    %{
      agent
      | mcp: intersect_grants(agent.mcp, Map.get(parent_ctx, :mcp_grants, %{})),
        sandbox: inherit_sandbox(parent_ctx, agent.sandbox),
        permissions: Nous.Permissions.Policy.strictest(parent_permissions, agent.permissions),
        plugins: inherit_decision_guard(parent_ctx, agent.plugins)
    }
  end

  defp intersect_grants(requested, parent) do
    for {server, names} <- requested,
        allowed = Map.get(parent, server, []),
        shared = Enum.filter(names, &(&1 in allowed)),
        shared != [],
        into: %{},
        do: {server, shared}
  end

  # The parent's DecisionGuard config travels as confinement (see
  # @confinement_keys); the plugin that enforces it must travel too, or the
  # forwarded config would sit unread in a child that lacks the plugin.
  defp inherit_decision_guard(parent_ctx, plugins) do
    deps = Map.get(parent_ctx, :deps) || %{}

    if Map.get(deps, :decision_guard_config) && Nous.Plugins.DecisionGuard not in plugins,
      do: [Nous.Plugins.DecisionGuard | plugins],
      else: plugins
  end

  # Template has no sandbox of its own: thread the parent's session policy
  # through unchanged. When that is also nil, the sub-agent resolves from the
  # forwarded :workspace_root dep + app config — the same effective policy the
  # parent runs under, so there is nothing to thread.
  defp inherit_sandbox(parent_ctx, nil), do: Map.get(parent_ctx, :sandbox)

  defp inherit_sandbox(parent_ctx, template_sandbox) do
    # A template sandbox would become the sub-agent's SESSION policy, which
    # outranks deps[:workspace_root] in Nous.Sandbox.Policy.resolve/2 — so it
    # must be bounded by the parent's EFFECTIVE policy even when the parent set
    # no session override: a nil ctx.sandbox means "resolve from deps + app
    # config", NOT "unrestricted". Resolving here pins the parent's mode and
    # workspace root before the template gets a say.
    parent_sandbox = Map.get(parent_ctx, :sandbox) || Nous.Sandbox.Policy.resolve(parent_ctx)

    # The workspace root and session always come from the parent: a template
    # may narrow the MODE but must never re-root confinement.
    mode =
      if stricter_mode?(template_sandbox.mode, parent_sandbox.mode),
        do: template_sandbox.mode,
        else: parent_sandbox.mode

    %{parent_sandbox | mode: mode}
  end

  # Nous.Sandbox.Policy.modes/0 orders modes widest-confinement (strictest)
  # first: :read_only < :workspace_write < :danger_full_access.
  defp stricter_mode?(a, b) do
    modes = Nous.Sandbox.Policy.modes()
    Enum.find_index(modes, &(&1 == a)) < Enum.find_index(modes, &(&1 == b))
  end

  # ===========================================================================
  # Parallel-specific helpers
  # ===========================================================================

  defp run_parallel_task(ctx, task_spec, index) do
    task_prompt = Map.fetch!(task_spec, "task")
    template_name = Map.get(task_spec, "template")

    with :ok <- Nous.MCP.Runtime.status(Map.get(ctx, :mcp_runtime)),
         {:ok, agent} <- resolve_agent(ctx, template_name, task_spec) do
      run_sub_agent(agent, task_prompt, ctx, index, template_name)
    end
  end

  defp format_parallel_result({:ok, {:ok, result}}, task_spec) do
    %{
      task: Map.get(task_spec, "task"),
      success: true,
      output: result.output,
      tokens_used: result.tokens_used,
      iterations: result.iterations
    }
  end

  defp format_parallel_result({:ok, {:error, reason}}, task_spec) do
    %{
      task: Map.get(task_spec, "task"),
      success: false,
      error: reason
    }
  end

  defp format_parallel_result({:exit, reason}, task_spec) do
    %{
      task: Map.get(task_spec, "task"),
      success: false,
      error: "Sub-agent crashed: #{inspect(reason)}"
    }
  end
end
