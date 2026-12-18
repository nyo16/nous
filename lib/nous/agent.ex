defmodule Nous.Agent do
  @moduledoc """
  Primary interface for AI agents.

  An Agent is a stateless configuration object that defines how to interact
  with an AI model. It specifies the model, instructions, tools, and output format.

  ## Example

      # Simple agent
      agent = Agent.new("openai:gpt-4o-mini",
        instructions: "Be helpful and concise"
      )

      {:ok, result} = Agent.run(agent, "What is 2+2?")
      IO.puts(result.output) # "4"

      # Agent with tools
      agent = Agent.new("groq:llama-3.3-70b-versatile",
        instructions: "Help users find information",
        tools: [&MyTools.search/2]
      )

      {:ok, result} = Agent.run(agent, "Search for Elixir tutorials",
        deps: %{database: MyApp.DB}
      )

  """

  alias __MODULE__
  alias Nous.{Fallback, Hook, Model, Tool, Types}

  @type t :: %Agent{
          model: Model.t(),
          fallback: [Model.t()],
          router: Nous.Router.t() | nil,
          output_type: Types.output_type(),
          structured_output: keyword(),
          prompt: String.t() | nil,
          mcp: %{optional(String.t()) => [String.t()]},
          validate_tool_names: boolean(),
          instructions: String.t() | function() | nil,
          system_prompt: String.t() | function() | nil,
          deps_type: module() | nil,
          name: String.t(),
          model_settings: map(),
          retries: non_neg_integer(),
          tools: [Tool.t()],
          plugins: [module()],
          hooks: [Hook.t()],
          skills: [module() | String.t() | Nous.Skill.t() | {:group, atom()}],
          end_strategy: :early | :exhaustive,
          enable_todos: boolean(),
          behaviour_module: module() | nil,
          permissions: Nous.Permissions.Policy.t() | nil,
          sandbox: Nous.Sandbox.Policy.t() | nil,
          code_mode: Nous.CodeMode.mode() | nil,
          parallel_tool_calls: boolean(),
          max_iterations: pos_integer() | nil,
          profile: Nous.Profile.Applied.t() | nil
        }

  @enforce_keys [:model]
  defstruct [
    :model,
    :deps_type,
    # nil only for a hand-built struct that skipped new/2; new/2 always sets
    # it. The default lives in new/2, not on the struct or in
    # Nous.Agent.Behaviour: a struct default or attribute would be a
    # compile-time reference from this module to one implementation, and the
    # behaviour naming one of its implementers is the cycle the arch audit
    # flagged (A-M2).
    :behaviour_module,
    fallback: [],
    router: nil,
    output_type: :string,
    structured_output: [],
    prompt: nil,
    mcp: %{},
    validate_tool_names: false,
    instructions: nil,
    system_prompt: nil,
    name: nil,
    model_settings: %{},
    retries: 1,
    tools: [],
    plugins: [],
    hooks: [],
    skills: [],
    end_strategy: :early,
    enable_todos: false,
    permissions: nil,
    sandbox: nil,
    code_mode: nil,
    parallel_tool_calls: false,
    # nil: the runner's default (10). A run's `:max_iterations` option wins.
    max_iterations: nil,
    # The applied `Nous.Profile` and the base text it replaced; set by
    # new/2's `:profile` (see Nous.Profile.apply/2).
    profile: nil
  ]

  # Read by `Nous.Model.parse/2` / `Nous.Model.new/3` from the same keyword list.
  @model_opts [
    :base_url,
    :api_key,
    :organization,
    :project,
    :enable_long_context,
    :beta,
    :receive_timeout,
    :default_settings,
    :stream_normalizer,
    :headers,
    :llamacpp_model
  ]

  @agent_opts [
    :output_type,
    :structured_output,
    :prompt,
    :mcp,
    :validate_tool_names,
    :instructions,
    :system_prompt,
    :deps_type,
    :name,
    :model_settings,
    :retries,
    :enable_todos,
    :tools,
    :plugins,
    :hooks,
    :skills,
    :skill_dirs,
    :end_strategy,
    :behaviour_module,
    :fallback,
    :router,
    :permissions,
    :sandbox,
    :code_mode,
    :parallel_tool_calls,
    :max_iterations,
    :profile
  ]

  @known_opts Enum.sort(@agent_opts ++ @model_opts)

  @doc false
  @spec option_keys() :: [atom()]
  def option_keys, do: @known_opts

  # Keys people reach for at the top level that belong somewhere else.
  @model_settings_keys [
    :temperature,
    :max_tokens,
    :top_p,
    :top_k,
    :stop,
    :stop_sequences,
    :seed,
    :frequency_penalty,
    :presence_penalty,
    :tool_choice,
    :response_format,
    :extra_body
  ]

  @run_opts [:message_history, :context, :usage_limits, :callbacks, :notify_pid]

  @doc """
  Create a new agent.

  ## Parameters
    * `model_string` - Model in format "provider:model-name"
    * `opts` - Configuration options

  ## Options

  An option not listed here raises `ArgumentError`, so a misplaced key cannot
  be silently ignored. Sampling settings (`:temperature`, `:max_tokens`,
  `:extra_body`, …) go under `:model_settings`; `:deps` is an option of
  `run/3`.

    * Model options are passed to `Nous.Model.parse/2` (see
      `Nous.Model.new/3`): `:base_url`, `:api_key`, `:organization`,
      `:project`, `:enable_long_context`, `:beta`, `:receive_timeout`,
      `:default_settings`, `:stream_normalizer`, `:headers`, and
      `:llamacpp_model` for `llamacpp:` models
    * `:output_type` - Expected output type (`:string`, Ecto schema, schemaless map, JSON schema, or guided mode tuple)
    * `:structured_output` - Structured output options (`mode:`, `max_retries:`)
    * `:prompt` - Default user message for `run/1`
    * `:mcp` - Selected MCP connections and tools, e.g. `[docs: [:search]]`
    * `:instructions` - Static instructions or function returning instructions
    * `:system_prompt` - Static system prompt or function. Pass `:instructions`
      or `:system_prompt`, not both: `new/2` raises `ArgumentError` when both
      are set (the runner would use only `:instructions`)
    * `:deps_type` - Module defining dependency structure
    * `:name` - Agent name for logging
    * `:model_settings` - Model settings (temperature, max_tokens, etc.)
    * `:retries` - Default retry count for tools
    * `:enable_todos` - Enable automatic todo tracking (default: false)
    * `:tools` - List of tool functions, tool modules or `Nous.Tool` structs
    * `:validate_tool_names` - Raise `ArgumentError` when two tools share a
      name (default: `false`)
    * `:plugins` - List of plugin modules implementing `Nous.Plugin` behaviour
    * `:hooks` - List of `Nous.Hook` structs for lifecycle interception
    * `:skills` - List of skill modules, directory paths, `Nous.Skill` structs, or `{:group, atom()}`
    * `:skill_dirs` - List of directory paths to scan for `.md` skill files (convenience for `:skills`)
    * `:end_strategy` - How to handle tool calls (`:early` or `:exhaustive`)
    * `:behaviour_module` - Agent behaviour module (default: `Nous.Agents.BasicAgent`)
    * `:fallback` - Ordered list of fallback model strings or `Model` structs to try
      when the primary model fails with a provider/model error
    * `:router` - Optional `{module, opts}` implementing `Nous.Router` that
      picks the chat model before each request at the configured granularity
      (`:per_turn` by default), e.g. `{Nous.Router.DecisionModel, model: dm,
      tiers: [simple: "openai:gpt-4o-mini", complex: "openai:gpt-4o"]}`. The
      routed model heads the fallback chain; `:default` or a router error
      uses this agent's model. Validated by `Nous.Router.new/1`. Not applied
      to `run_stream/3`. Sub-agents do not inherit it.
    * `:permissions` - Optional `Nous.Permissions.Policy` enforced at runtime:
      blocked tools are removed from the model's tool list and approval-required
      tools must pass the approval handler (see `Nous.Permissions`)
    * `:sandbox` - Optional OS-level confinement for subprocesses that tools
      spawn (`Nous.Tools.Bash`). Accepts a mode atom (`:read_only`,
      `:workspace_write`, `:danger_full_access`), a keyword list
      (`[mode: :workspace_write, workspace_root: "/srv/ws"]`), or a
      `Nous.Sandbox.Policy` struct; anything non-nil is normalized through
      `Nous.Sandbox.Policy.new/1`. `nil` (the default) falls back to the
      `config :nous, :sandbox_mode` application setting.

      Without an explicit `:workspace_root`, the root is bound per run from
      `deps[:workspace_root]` (then the current directory), so one agent can
      serve runs with different workspaces. Subprocesses also run *in* that
      root, so relative paths mean the same files the file tools see.

      This is a **sibling** knob to `:permissions`, not a replacement for it:
      permissions decide whether a tool may run at all, the sandbox confines
      what the subprocess that tool spawns may touch once it is running. A
      blocked tool never executes; a sandboxed tool executes with the OS
      refusing its writes. Use both.
    * `:code_mode` - How the model reaches tools: `:native` (direct tool calls,
      the classic behaviour), `:code` (the model sees only `run_code` and calls
      tools from inside a program), or `:both` (it picks per turn). Accepts the
      atom or its string form. `nil` (the default) falls back to the
      `config :nous, :code_mode` application setting, and then to `:both` —
      which behaves as `:native` unless a `Nous.CodeRuntime` provider is
      configured, so this option changes nothing until you configure one. Like
      `:sandbox` and `:permissions` this is a runtime knob, not a prompt: see
      `Nous.CodeMode`.
    * `:parallel_tool_calls` - Execute multiple tool calls from one model
      response concurrently (default: `false`). The `:pre_tool_use` hooks of
      the calls run concurrently (results keep call order); approval checks
      and post-processing (`:post_tool_use` hooks, callbacks, `merge_deps`)
      stay sequential in call order, and the tool executions fan out. Result
      messages keep the original call order. Tools already cannot observe each other's
      context updates within a turn (the run context is snapshotted before the
      tool loop), but external side effects (HTTP calls, DB writes) will
      interleave — leave this off if your tools depend on sequential
      side-effect ordering within a single response
    * `:max_iterations` - Iteration ceiling for every run of this agent: how
      many model requests one `run/3` may make before it fails with
      `Nous.Errors.MaxIterationsExceeded` (default: 10). A run's own
      `:max_iterations` option overrides it. Must be a positive integer.
    * `:profile` - A `Nous.Profile` replacing the agent's instructions and
      tool descriptions with its text (see `Nous.Profile`). It is validated
      against the options above and applied here; an invalid or stale profile
      raises `Nous.Errors.ProfileError`. Load one with `Nous.Profile.load!/1`.
      The agent keeps its base text, so a run's `:profile` option can switch
      to another profile or back to none.

  ## Examples

      # OpenAI
      agent = Agent.new("openai:gpt-4o-mini")

      # Groq Llama with settings
      agent = Agent.new("groq:llama-3.3-70b-versatile",
        instructions: "Be concise",
        model_settings: %{temperature: 0.7, max_tokens: 1000}
      )

      # Local LM Studio
      agent = Agent.new("lmstudio:qwen3-vl-4b-thinking-mlx",
        instructions: "Always answer in rhymes"
      )

      # With tools
      agent = Agent.new("openai:gpt-4o-mini",
        tools: [&MyTools.search/2, &MyTools.calculate/2]
      )

  """
  @spec new(String.t(), keyword()) :: t()
  def new(model_string, opts \\ []) do
    check_known_opts!(opts)
    check_prompt_slots!(opts)
    model = Model.parse(model_string, opts)

    agent = %Agent{
      model: model,
      fallback: Fallback.parse_fallback_models(Keyword.get(opts, :fallback, [])),
      router: Nous.Router.new(Keyword.get(opts, :router)),
      output_type: Keyword.get(opts, :output_type, :string),
      structured_output: Keyword.get(opts, :structured_output, []),
      prompt: validate_prompt(Keyword.get(opts, :prompt)),
      mcp: Nous.MCP.normalize_mcp!(Keyword.get(opts, :mcp, %{})),
      validate_tool_names: Keyword.get(opts, :validate_tool_names, false),
      instructions: Keyword.get(opts, :instructions),
      system_prompt: Keyword.get(opts, :system_prompt),
      deps_type: Keyword.get(opts, :deps_type),
      name: Keyword.get(opts, :name, generate_name()),
      model_settings: Keyword.get(opts, :model_settings, %{}),
      retries: Keyword.get(opts, :retries, 1),
      enable_todos: Keyword.get(opts, :enable_todos, false) == true,
      tools: parse_tools(Keyword.get(opts, :tools, [])),
      plugins:
        ensure_skills_plugin(
          Keyword.get(opts, :plugins, []),
          merge_skill_dirs(Keyword.get(opts, :skills, []), Keyword.get(opts, :skill_dirs, []))
        ),
      hooks: Keyword.get(opts, :hooks, []),
      skills:
        merge_skill_dirs(Keyword.get(opts, :skills, []), Keyword.get(opts, :skill_dirs, [])),
      end_strategy: Keyword.get(opts, :end_strategy, :early),
      behaviour_module: Keyword.get(opts, :behaviour_module) || default_behaviour(),
      permissions: Keyword.get(opts, :permissions),
      sandbox: normalize_sandbox(Keyword.get(opts, :sandbox)),
      code_mode: normalize_code_mode(Keyword.get(opts, :code_mode)),
      parallel_tool_calls: Keyword.get(opts, :parallel_tool_calls, false),
      max_iterations: validate_max_iterations(Keyword.get(opts, :max_iterations))
    }

    if agent.validate_tool_names do
      names = Enum.map(agent.tools, & &1.name)

      case names -- Enum.uniq(names) do
        [name | _] -> raise ArgumentError, "duplicate tool name #{inspect(name)}"
        [] -> :ok
      end
    end

    apply_profile!(agent, Keyword.get(opts, :profile))
  end

  @doc "Run with the agent’s default user prompt. Returns `{:error, :prompt_required}` if it has none."
  @spec run(t()) :: {:ok, map()} | {:error, term()}
  def run(%Agent{} = agent), do: run(agent, [])

  @doc """
  Run agent synchronously.

  ## Input Formats

  The second argument accepts multiple formats:

  - **String prompt**: Simple string message from user
  - **Keyword list**: Use `:messages` for custom message list, `:context` to continue from previous run

  ## Options
    * `:principal` - Authenticated caller supplied for this run
    * `:deps` - Dependencies to pass to tools and prompts
    * `:message_history` - Previous messages to continue conversation
    * `:system_message` - `:agent` (default) or `:caller`. Under `:agent` the
      agent's prompt comes first: it replaces the first leading system
      message of `:message_history` or `:messages` (with a warning when that
      message does not start with the agent's instructions), further leading
      copies of it are dropped, and other system messages (such as a
      `[Conversation Summary]`) stay. An agent with no prompt keeps your
      messages as given. Under `:caller` your own leading system message is
      sent instead. Any other value raises `ArgumentError`
    * `:usage_limits` - Usage limits for this run
    * `:model_settings` - Override model settings for this run
    * `:callbacks` - Map of callback functions for events
    * `:notify_pid` - PID to receive event messages
    * `:context` - Existing context to continue from
    * `:output_type` - Override the agent's `output_type` for this run
    * `:structured_output` - Override the agent's `structured_output` options for this run
    * `:sandbox` - Override the agent's `sandbox` policy for this run (same
      shapes as the `:sandbox` option to `new/2`)
    * `:router` - Override the agent's `router` for this run (same shapes as
      the `:router` option to `new/2`; `nil` disables routing)
    * `:profile` - Run with this `Nous.Profile` instead of the agent's (it is
      applied to the agent's base text), or with the base text for `nil`. An
      invalid profile returns `{:error, %Nous.Errors.ProfileError{}}` before
      any model call. When it differs from the profile a continued
      `:context` was started with, the conversation's leading system message
      is replaced (a logged message event) and
      `[:nous, :profile, :switched]` is emitted; a caller's system message
      kept with `system_message: :caller` returns `{:error, %ProfileError{reason:
      :system_message_diverged}}` instead

  ## Examples

      # String prompt
      {:ok, result} = Agent.run(agent, "What is the capital of France?")
      IO.puts(result.output) # "Paris"

      # With dependencies
      {:ok, result} = Agent.run(agent, "Search for users",
        deps: %{database: MyApp.DB}
      )

      # Message list directly. The agent's instructions (or system prompt) and
      # any structured-output instructions go first, as for a string prompt.
      {:ok, result} = Agent.run(agent, messages: [Message.user("What is 2+2?")])

      # Your own system message instead of the agent's prompt
      {:ok, result} = Agent.run(agent,
        messages: [
          Message.system("Be concise"),
          Message.user("What is 2+2?")
        ],
        system_message: :caller
      )

      # Continue from previous context
      {:ok, result1} = Agent.run(agent, "First question")
      {:ok, result2} = Agent.run(agent, "Follow up",
        context: result1.context
      )

      # Continue with history you keep yourself. `new_messages` is exactly what
      # a run appended (its user prompt, then the replies), so the history is
      # the concatenation of every run's `new_messages`
      {:ok, result2} = Agent.run(agent, "Tell me more",
        message_history: result1.new_messages
      )

      {:ok, result3} = Agent.run(agent, "And then?",
        message_history: result1.new_messages ++ result2.new_messages
      )

      # With callbacks
      {:ok, result} = Agent.run(agent, "Hello",
        callbacks: %{
          on_llm_new_delta: fn _, text -> IO.write(text) end
        }
      )

      # Streaming + tool execution (works across providers)
      {:ok, result} = Agent.run(agent, "Search and summarize",
        stream: true,
        callbacks: %{
          on_llm_new_delta: fn _, text -> IO.write(text) end,
          on_llm_new_thinking_delta: fn _, text -> IO.write(["[thinking] ", text]) end,
          on_tool_call: fn _, call -> IO.inspect(call, label: "tool") end
        }
      )

  See `Nous.AgentRunner.run/3` for the full option list. The `:stream` option
  combines per-token deltas with the regular tool-call loop.

  ## Returns

      {:ok, %{
        output: "Result text or structured output",
        usage: %Usage{...},
        all_messages: [...],
        new_messages: [...],  # what this run appended, its user prompt first
        new_messages_truncated?: false,  # true if compaction folded part of it away
        context: %Context{...}  # Can be used for continuation
      }}

      {:error, reason}

  """
  @spec run(t(), String.t() | keyword(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(agent, input, opts \\ [])

  # String prompt
  def run(%Agent{} = agent, prompt, opts) when is_binary(prompt) do
    Nous.AgentRunner.run(agent, prompt, opts)
  end

  # Keyword input with messages or context
  def run(%Agent{} = agent, input, opts) when is_list(input) do
    merged_opts = Keyword.merge(input, opts)

    cond do
      Keyword.has_key?(merged_opts, :messages) ->
        # Build context from messages
        messages = Keyword.fetch!(merged_opts, :messages)
        run_with_messages(agent, messages, Keyword.delete(merged_opts, :messages))

      Keyword.has_key?(merged_opts, :context) ->
        # Continue from existing context - need a prompt
        {:error, :prompt_required_with_context}

      is_binary(agent.prompt) ->
        Nous.AgentRunner.run(agent, agent.prompt, merged_opts)

      true ->
        {:error, :prompt_required}
    end
  end

  defp run_with_messages(agent, messages, opts) do
    with {:ok, ctx} <- Nous.AgentRunner.messages_context(agent, messages, opts) do
      Nous.AgentRunner.run_with_context(agent, ctx, opts)
    end
  end

  @doc """
  Run agent with streaming.

  Returns a stream that yields events as they occur. The agent's `router` is
  not consulted: a stream is one request on `agent.model` and its fallback
  chain (see `Nous.Router`).

  ## Events
    * `{:text_delta, text}` - Incremental text update
    * `{:tool_call, call}` - Tool is being called
    * `{:tool_result, result}` - Tool execution completed
    * `{:complete, result}` - Final result

  ## Example

      {:ok, stream} = Agent.run_stream(agent, "Tell me a story")

      stream
      |> Stream.each(fn
        {:text_delta, text} -> IO.write(text)
        {:complete, result} -> IO.puts("\\nDone!")
      end)
      |> Stream.run()

  """
  @spec run_stream(t(), String.t(), keyword()) :: {:ok, Enumerable.t()} | {:error, term()}
  def run_stream(%Agent{} = agent, prompt, opts \\ []) do
    Nous.AgentRunner.run_stream(agent, prompt, opts)
  end

  @doc """
  Register a tool with the agent.

  Returns a new agent with the tool added.

  ## Options
    * `:name` - Custom tool name (default: function name)
    * `:description` - Custom description
    * `:retries` - Retry count for this tool
    * `:requires_approval` - Whether tool needs human approval

  ## Example

      agent = Agent.new("openai:gpt-4o-mini")
      agent = Agent.tool(agent, &MyTools.search/2,
        description: "Search the database"
      )

  """
  @deprecated "Prefer Agent.new/2 with the :tools option, or build %Nous.Tool{} directly"
  @spec tool(t(), function(), keyword()) :: t()
  def tool(%Agent{} = agent, tool_fun, opts \\ []) do
    tool = Tool.from_function(tool_fun, opts)
    %{agent | tools: [tool | agent.tools]}
  end

  # Private functions

  @spec parse_tools([function() | module() | Tool.t()]) :: [Tool.t()]
  defp parse_tools(tools) do
    Enum.map(tools, fn
      %Tool{} = tool -> tool
      fun when is_function(fun) -> Tool.from_function(fun)
      # Accept bare behaviour modules (e.g. `tools: [Nous.Tools.Bash]`), as the
      # README/AGENTS docs show. Routing through from_module/1 also preserves
      # metadata flags like requires_approval.
      mod when is_atom(mod) -> Tool.from_module(mod)
    end)
  end

  @spec generate_name() :: String.t()
  defp generate_name do
    "agent_#{:erlang.unique_integer([:positive])}"
  end

  # `nil` means "unset" — resolution falls back to `config :nous, :sandbox_mode`
  # at spawn time. Anything else is normalized eagerly so a bad mode raises at
  # agent construction rather than mid-run inside a tool call.
  @spec normalize_sandbox(term()) :: Nous.Sandbox.Policy.t() | nil
  defp normalize_sandbox(nil), do: nil
  defp normalize_sandbox(sandbox), do: Nous.Sandbox.Policy.new(sandbox)

  # A function, not an attribute: a module alias evaluated in the module body
  # is a compile-time dependency on Nous.Agents.BasicAgent; inside a function
  # it is a runtime one, which is all a default needs.
  defp default_behaviour, do: Nous.Agents.BasicAgent

  # Same contract as :sandbox — `nil` defers to application config at run time,
  # anything else is normalized eagerly so a typo raises here and not three
  # iterations into a run.
  @spec normalize_code_mode(term()) :: Nous.CodeMode.mode() | nil
  defp normalize_code_mode(nil), do: nil
  defp normalize_code_mode(mode), do: Nous.CodeMode.new(mode)

  # Only key names reach the message: values may be credentials.
  defp check_known_opts!(opts) do
    unknown =
      Enum.reduce(opts, [], fn
        {key, _}, acc when key in @known_opts -> acc
        {key, _}, acc when is_atom(key) -> [key | acc]
        _, _ -> raise ArgumentError, "Nous.Agent.new/2 expects a keyword list of options"
      end)

    if unknown != [] do
      keys = unknown |> Enum.reverse() |> Enum.uniq()

      raise ArgumentError,
            "unknown option#{if match?([_], keys), do: "", else: "s"} " <>
              Enum.map_join(keys, ", ", &inspect/1) <>
              " for Nous.Agent.new/2." <>
              Enum.map_join(keys, "", &unknown_opt_hint/1) <>
              " See Nous.Agent.new/2 for accepted options."
    end
  end

  defp unknown_opt_hint(:deps),
    do: " :deps is a Nous.run/3 option: Nous.run(agent, prompt, deps: %{...})."

  defp unknown_opt_hint(key) when key in @run_opts,
    do: " #{inspect(key)} is a Nous.run/3 option, not an agent option."

  defp unknown_opt_hint(key) when key in @model_settings_keys,
    do: " #{inspect(key)} belongs under :model_settings: model_settings: %{#{key}: ...}."

  defp unknown_opt_hint(_key), do: ""

  # Both slots set means one is silently ignored (the runner reads
  # `:instructions` first), and a profile could not say which one it replaces.
  defp check_prompt_slots!(opts) do
    if Keyword.get(opts, :instructions) != nil and Keyword.get(opts, :system_prompt) != nil do
      raise ArgumentError,
            "pass :instructions or :system_prompt, not both (:instructions would shadow " <>
              ":system_prompt)"
    end
  end

  defp validate_prompt(nil), do: nil
  defp validate_prompt(prompt) when is_binary(prompt), do: prompt
  defp validate_prompt(_), do: raise(ArgumentError, ":prompt expects a string")

  defp apply_profile!(agent, nil), do: agent
  defp apply_profile!(agent, profile), do: Nous.Profile.apply!(profile, agent)

  # Fail loudly: a nil/zero/non-integer ceiling would otherwise either be
  # ignored or reach the iteration loop as "no cap".
  defp validate_max_iterations(nil), do: nil
  defp validate_max_iterations(max) when is_integer(max) and max > 0, do: max

  defp validate_max_iterations(other) do
    raise ArgumentError, ":max_iterations must be a positive integer, got: #{inspect(other)}"
  end

  # Auto-include Skills plugin when skills are configured
  defp ensure_skills_plugin(plugins, []), do: plugins

  defp ensure_skills_plugin(plugins, _skills) do
    if Nous.Plugins.Skills in plugins do
      plugins
    else
      plugins ++ [Nous.Plugins.Skills]
    end
  end

  # Merge skill_dirs into skills list (directories become string entries)
  defp merge_skill_dirs(skills, []), do: skills
  defp merge_skill_dirs(skills, dirs), do: skills ++ dirs
end
