defmodule Nous do
  @moduledoc """
  Build and run agents with a model, instructions and Elixir tools.

  ## Quick Start

      agent = Nous.new("openai:gpt-4o-mini", instructions: "Reply with just the French phrase I ask for.")
      {:ok, reply} = Nous.run(agent, "How do I say good evening?")
      IO.puts(reply.output)
      # Bonsoir !

  `new/2` returns a reusable configuration; each `run/3` starts a fresh
  conversation unless you pass `context: reply.context`.

  ## With Tools

  A tool is a function of the run context and the model's arguments (a
  string-keyed map):

      length_tool = Nous.Tool.from_function(&Nous.Tools.StringTools.string_length/2,
        description: "Count the characters in text.",
        parameters: %{
          "type" => "object",
          "properties" => %{"text" => %{"type" => "string"}},
          "required" => ["text"]
        }
      )

      agent = Nous.new("openai:gpt-4o-mini", tools: [length_tool])
      {:ok, result} = Nous.run(agent, "Use string_length to count the characters in 'Bonsoir'.")

  `:tools` also accepts bare function captures and `Nous.Tool.Behaviour`
  modules. Use `Nous.Tool.from_function/2` to specify the argument schema.

  ## Other Models

      Nous.new("anthropic:claude-haiku-4-5")
      Nous.new("groq:llama-3.3-70b-versatile")
      Nous.new("ollama:qwen3")
      Nous.new("lmstudio:qwen3-vl-4b-thinking-mlx")

  Sampling settings go under `:model_settings`
  (`model_settings: %{temperature: 0.2}`) and tool dependencies are passed per
  run (`Nous.run(agent, prompt, deps: %{...})`). See `Nous.Agent.new/2` for
  every option.

  ## Decisions without an agent

  `decide/4` answers typed questions without generating text. To compare
  saved decisions without making model calls, see `Nous.Eval.Decision`.

  ## Deep Research

  With `BRAVE_API_KEY` set, use `Nous.Research` for a report with citations:

      {:ok, report} = Nous.Research.run(
        "Best practices for Elixir deployment",
        model: "openai:gpt-4o",
        search_tool: &Nous.Tools.BraveSearch.web_search/2
      )
      IO.puts(report.content)

  """

  alias Nous.Agent

  @doc """
  Create a new agent (shorthand for Agent.new/2).

  ## Examples

      # OpenAI
      agent = Nous.new("openai:gpt-4o-mini")

      # Groq (fast inference)
      agent = Nous.new("groq:llama-3.1-8b-instant")

      # Local LM Studio
      agent = Nous.new("lmstudio:qwen3-vl-4b-thinking-mlx")

      # With options
      agent = Nous.new("openai:gpt-4o-mini",
        instructions: "Be helpful",
        tools: [&MyTools.search/2],
        model_settings: %{temperature: 0.7}
      )

      # Route each turn to a model tier (see Nous.Router)
      agent = Nous.new("openai:gpt-4o",
        router:
          {Nous.Router.DecisionModel,
           model: Nous.DecisionModel.parse("workers_ai:clef-flash"),
           tiers: [simple: "openai:gpt-4o-mini", complex: "openai:gpt-4o"]}
      )

  """
  @spec new(String.t(), keyword()) :: Agent.t()
  defdelegate new(model_string, opts \\ []), to: Agent

  @doc """
  Load an agent from a YAML or JSON file. Returns `{:ok, agent}` or
  `{:error, exception}`. The extension selects the format.

  Only `model` is required. Optional fields are `name`, `instructions`, `prompt`, `mcp`,
  `tools`, `plugins`, `fallback`, `retries`, `max_iterations`,
  `parallel_tool_calls` and `model_settings` (temperature, max_tokens, top_p).
  Tools and plugins accept one name or an ordered list. Fallbacks take an
  ordered list of model strings.

  Pass the tools the file may select in `:tools` (modules or `Nous.Tool`
  structs). Each uses its declared tool name. Pass plugins as a string-keyed
  map in `:plugins`. Allow MCP selections via `:mcp`, e.g.
  `%{"docs" => ["search", "fetch"]}`. All three registries default to empty.
  Pass a host-owned `Nous.Permissions.Policy` in `:permissions` and primary
  model connection settings in `:model_options`.

  Restrict the primary model and every fallback with `:allowed_models`
  (exact `"provider:model"` strings), `:allowed_providers` (prefix strings
  or atoms), or both. When both are set a model must satisfy both lists.

  Set positive integer ceilings with `:max_iterations` and `:max_tokens`,
  and non-negative integer ceilings with `:max_retries` and `:max_fallbacks`.
  Values above a ceiling are rejected. Omitted iteration and retry counts
  use the lower of the default and the ceiling; omitted `max_tokens` uses
  the ceiling when supplied.

      {:ok, agent} = Nous.load_agent("research.yml", tools: [Nous.Tools.FileRead])

  The equivalent Elixir block is documented in `Nous.DSL`.
  """
  @spec load_agent(Path.t(), keyword()) :: {:ok, Agent.t()} | {:error, Exception.t()}
  defdelegate load_agent(path, opts \\ []), to: Nous.Agent.Definition, as: :load

  @doc "Load a YAML or JSON agent, raising on invalid definitions or unreadable files."
  @spec load_agent!(Path.t(), keyword()) :: Agent.t()
  defdelegate load_agent!(path, opts \\ []), to: Nous.Agent.Definition, as: :load!

  @doc "Run with the agent’s default user prompt. Returns `{:error, :prompt_required}` if it has none."
  @spec run(Agent.t()) :: {:ok, map()} | {:error, term()}
  defdelegate run(agent), to: Agent

  @doc """
  Run an agent with a prompt (shorthand for Agent.run/3).

  ## Examples

      {:ok, result} = Nous.run(agent, "What is the capital of France?")
      IO.puts(result.output)

      # With dependencies
      {:ok, result} = Nous.run(agent, "Search for users",
        deps: %{database: MyApp.DB}
      )

  """
  @spec run(Agent.t(), String.t() | keyword(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate run(agent, prompt, opts \\ []), to: Agent

  @doc """
  Run an agent with streaming (shorthand for Agent.run_stream/3).

  The agent's `router` is not consulted here (see `Nous.Router`); use
  `run/3` with `stream: true` for a routed, streamed run.

  ## Example

      {:ok, stream} = Nous.run_stream(agent, "Tell me a story")

      stream
      |> Stream.each(fn
        {:text_delta, text} -> IO.write(text)
        {:complete, _} -> IO.puts("\\nDone!")
      end)
      |> Stream.run()

  """
  @spec run_stream(Agent.t(), String.t(), keyword()) :: {:ok, Enumerable.t()} | {:error, term()}
  defdelegate run_stream(agent, prompt, opts \\ []), to: Agent

  # Simple LLM API (without agents)

  @doc """
  Generate text from a model without creating an agent.

  This is a simpler API for text generation. Supports tools - if the model
  calls a tool, it will be executed and the conversation continues until
  the model returns a text response.

  ## Examples

      {:ok, text} = Nous.generate_text("openai:gpt-4o-mini", "What is 2+2?")

      {:ok, text} = Nous.generate_text("anthropic:claude-haiku-4-5", "Hello",
        system: "You are a pirate",
        temperature: 0.7,
        max_tokens: 500
      )

      # With tools
      weather_tool = Nous.Tool.from_function(&MyTools.get_weather/2,
        name: "get_weather",
        description: "Get weather for a city",
        parameters: %{
          "type" => "object",
          "properties" => %{
            "location" => %{"type" => "string", "description" => "City name"}
          },
          "required" => ["location"]
        }
      )

      {:ok, text} = Nous.generate_text("openai:gpt-4o-mini", "What's the weather in Paris?",
        tools: [weather_tool]
      )

  ## Options

    * `:system` - System prompt
    * `:temperature` - Sampling temperature (0.0 to 2.0)
    * `:max_tokens` - Maximum tokens to generate
    * `:top_p` - Nucleus sampling parameter
    * `:base_url` - Override API base URL
    * `:api_key` - Override API key
    * `:headers` - Extra HTTP headers for every provider request (see `Nous.Model.new/3`)
    * `:tools` - List of tool functions or `Nous.Tool` structs
    * `:deps` - Dependencies to pass to tool functions
    * `:fallback` - Ordered list of fallback model strings or `Model` structs to try
      when the primary model fails with a provider/model error

  """
  @spec generate_text(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  defdelegate generate_text(model, prompt, opts \\ []), to: Nous.LLM

  @doc """
  Ask a decision model typed questions, without an agent or chat model.

      {:ok, result} = Nous.decide("workers_ai:clef-flash", %{"ticket" => "I paid twice"},
        issue: [type: :choice, instructions: "What is being reported?",
                criteria: [duplicate: "charged twice", other: "anything else"]])
      {:ok, answer} = Nous.DecisionModel.Result.fetch(result, :issue)

  With a string, options configure `Nous.DecisionModel.parse/2` (including
  `:base_url` or `:api_key`). With a preconfigured model, options go to
  `Nous.DecisionModel.decide/4`. `:timeout` works in both forms.
  """
  @spec decide(
          String.t() | Nous.DecisionModel.t(),
          term(),
          Nous.DecisionModel.Question.input(),
          keyword()
        ) ::
          {:ok, Nous.DecisionModel.Result.t()} | {:error, Nous.Errors.DecisionModelError.t()}
  def decide(model, state, questions, opts \\ [])

  def decide(model, state, questions, opts) when is_binary(model) do
    model |> Nous.DecisionModel.parse(opts) |> Nous.DecisionModel.decide(state, questions)
  end

  def decide(%Nous.DecisionModel{} = model, state, questions, opts) do
    Nous.DecisionModel.decide(model, state, questions, opts)
  end

  @doc """
  Generate text from a model, raising on error.

  ## Example

      text = Nous.generate_text!("openai:gpt-4o-mini", "What is 2+2?")
      IO.puts(text) # "4"

  """
  @spec generate_text!(String.t(), String.t(), keyword()) :: String.t()
  defdelegate generate_text!(model, prompt, opts \\ []), to: Nous.LLM

  @doc """
  Stream text from a model.

  Returns a stream that yields text chunks as strings.

  ## Example

      {:ok, stream} = Nous.stream_text("openai:gpt-4o-mini", "Write a haiku")
      stream |> Stream.each(&IO.write/1) |> Stream.run()

  ## Options

    Same as `generate_text/3` (including `:fallback`).

  """
  @spec stream_text(String.t(), String.t(), keyword()) :: {:ok, Enumerable.t()} | {:error, term()}
  defdelegate stream_text(model, prompt, opts \\ []), to: Nous.LLM
end
