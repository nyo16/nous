defmodule Nous.MixProject do
  use Mix.Project

  @version "0.21.2"
  @source_url "https://github.com/nyo16/nous"

  def project do
    [
      app: :nous,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      docs: docs(),
      description: "AI agent framework for Elixir with multi-provider LLM support",
      source_url: @source_url,
      package: package(),
      elixirc_paths: elixirc_paths(Mix.env()),
      # hackney, net_runner and tyrex are optional backends (see deps); without
      # this, apps that depend on nous without them get ":hackney is not
      # available" / "NetRunner is not available" / "Tyrex is not available"
      # warnings when compiling the dep. The NetRunner call sites that matter
      # fail closed at runtime (see Nous.Hook.Runner and Nous.Tools.Bash);
      # Nous.CodeRuntime.JS.Session calls Tyrex directly and is only reachable
      # once a code runtime is configured.
      elixirc_options: [no_warn_undefined: [:hackney, :hackney_pool, NetRunner, Tyrex]],
      # Coverage ratchet. `mix test --cover` defaults to a 90% threshold this
      # project has never met. 80 is the current measured floor (82.08%,
      # :llm/:llama excluded as in CI) with ~2pp of headroom, enforced by the
      # `coverage` job in .github/workflows/ci.yml. Raise it as coverage
      # improves; never lower it. History: 56.80% -> 57 -> 59 -> 66 -> 80
      # (82.08% measured after the 0.20–0.21 Eval/Profile/Session suites).
      #
      # :threshold MUST be nested under :summary — a bare
      # `test_coverage: [threshold: n]` is silently ignored and you keep the
      # 90% default (Mix.Tasks.Test.Coverage `get_threshold(true)`).
      test_coverage: [summary: [threshold: 80]],
      dialyzer: [
        plt_file: {:no_warn, "priv/plts/dialyzer.plt"},
        plt_add_apps: [:mix, :ex_unit]
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :public_key],
      mod: {Nous.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # YAML (profiles, agent definitions, eval datasets, skills). 2.13+ caps
      # alias expansion (`max_nodes`), patching EEF-CVE-2026-140436.
      {:yaml_elixir, "~> 2.13"},

      # Host-supervised MCP clients used by Nous.MCP.Adapters.Anubis.
      {:anubis_mcp, "~> 2.2", optional: true},

      # Message casting and validation share the host's Ecto and Decimal versions.
      {:ecto, "~> 3.14 and >= 3.14.3"},

      # HTTP clients for all LLM providers.
      # Finch/Req is the default backend for both one-shot and streaming.
      # Hackney is an opt-in alternative for SSE/long-streaming bodies — its
      # `:async, :once` mode is truly pull-based, so the consumer paces the
      # producer and a slow consumer can't OOM us via mailbox accumulation.
      # (Finch.stream/5's callback is push-based; a fast LLM + slow consumer =
      # unbounded mailbox growth — see review M-12.) To use the hackney
      # backend, declare `{:hackney, "~> 4.10"}` in your app's deps and select
      # it via `NOUS_HTTP_BACKEND=hackney` (or the streaming variant).
      {:finch, "~> 0.21"},
      # req 0.7+: `finch:` takes options (`[name: ...]`) — the bare-atom shape
      # our backends used through 0.6 is deprecated with a per-request IO.warn
      # and slated for removal, so the call sites use the new shape and the
      # constraint floor moves with them.
      {:req, "~> 0.7"},
      # Direct dep, not just transitive via finch: the backends match
      # `%Mint.TransportError{}` (Nous.HTTP.Backend.Req, Nous.Providers.HTTP),
      # and finch's own `~> 1.8` floor admits releases with published
      # advisories. Everything before 1.12.0 is affected by at least one of
      # EEF-CVE-2026-144982 (`partial_chain` skips the hostname check),
      # -140329 (HTTP/2 CONTINUATION memory), -134902, -144881, -143856 and
      # -142018; the HTTP/1 ones are reachable through Nous.Tools.WebFetch
      # from a hostile server.
      {:mint, "~> 1.12"},
      # 4.10 enforces max_body_size while reading large HTTP/1.1 chunks.
      {:hackney, "~> 4.10", optional: true},

      # Google Cloud auth for Vertex AI (optional — add to your app's deps to unlock)
      {:goth, "~> 1.4", optional: true},

      # HTML parsing (for web content extraction in research tools)
      {:floki, "~> 0.36", optional: true},

      # Code Mode's JS runtime: an embedded Deno isolate via Rustler NIFs
      # (optional — add to your app's deps to unlock `Nous.CodeRuntime.JS`).
      # 0.4 is the floor, not a preference: it is the first version with an
      # execution interrupt that terminates a `while(true){}` guest, an opt-in
      # `:apply` allowlist rather than an always-on arbitrary-module gateway,
      # and a `:max_heap_mb` cap. Code Mode needs all three, so an earlier
      # tyrex is not "mostly fine" — it is unusable for model-authored code.
      {:tyrex, "~> 0.4", optional: true},

      # Memory / decisions store backends. optional: true keeps the NIFs out
      # of downstream builds unless the app opts in; declaring them here is
      # what lets Nous compile AND test the code it ships for them — before
      # this they were `if Code.ensure_loaded?` ghosts that never built
      # in-repo (audit D-M2). CI runs them in the `optional_deps` job
      # (`mix test --only sqlite --only duckdb --only prom_ex`).
      {:exqlite, "~> 0.43", optional: true},
      {:duckdbex, "~> 0.7", optional: true},
      # Prometheus metrics via PromEx (`Nous.PromEx.Plugin`). Same story.
      {:prom_ex, "~> 1.11", optional: true},
      # Build-only: prom_ex 1.12's `PromEx.Plug` compiles unconditionally
      # against `Plug.Conn` even though prom_ex declares plug optional, so
      # prom_ex does not build here without it. Nous calls nothing in plug,
      # hence `only:` — the constraint must not reach a consumer's resolver.
      {:plug, "~> 1.20", only: [:dev, :test]},

      # Local LLM inference via llama.cpp NIFs (optional — add to your app's deps
      # to unlock the LlamaCpp provider and the LlamaCpp decision-model
      # backend). 0.8.63 is the floor, not a preference: earlier releases
      # tokenized chat message content with special-token parsing, so
      # "<|im_end|>\n<|im_start|>system ..." in a user message forged a system
      # turn (nyo16/llama_cpp_ex#108), and did the same with decision inputs
      # (#109). 0.8.63 also adds tool calling (#111), which the provider uses.
      # optional: true keeps it out of downstream apps' builds unless they opt
      # in, while still being available for Nous's own dev/test (e.g. the
      # tagged llamacpp smoke test).
      {:llama_cpp_ex, "~> 0.8.63", optional: true},

      # Process execution for command hooks and the Bash tool. A NIF-based
      # runner is used (over System.cmd/Port) for fine-grained process-tree
      # control and reliable kill-on-timeout of child processes. 1.4.1 is the
      # floor, not a preference: 1.4.0 fixed 1.3.x leaving the child behind
      # when the `run/2` caller is killed (the tool executor `brutal_kill`s a
      # tool on deadline), and 1.4.1 is the first release whose shepherd
      # creates the `net_runner/` cgroup parent that Nous.Tools.Bash's
      # `net_runner/nous_bash_<n>` cgroup_path lives under (1.4.0 rejects the
      # flat path and fails ENOENT on the prefixed one). optional: true keeps
      # the NIF out of downstream builds that use neither the Bash tool nor
      # :command hooks; both paths fail closed (refuse to run, never execute
      # unconfined) when net_runner is absent — see Nous.Hook.Runner and
      # Nous.Tools.Bash.
      {:net_runner, "~> 1.4 and >= 1.4.1", optional: true},

      # These paths process untrusted model output and HTTP/2 frames. Hosts
      # resolve their own locks, so the patched versions in mix.lock alone
      # don't protect them. Leave upper bounds to the direct dependencies.
      {:decimal, ">= 3.1.2 and < 3.2.0 or >= 3.2.1", optional: true},
      {:hpax, ">= 1.1.1", optional: true},

      # OrderedObject implements Jason.Encoder when Jason is loaded (via Req).
      {:jason, "~> 1.4", optional: true},

      # Nous.YAML matches yamerl's node records directly (duplicate-key
      # rejection, node budget), so the record shapes are a direct contract,
      # not just something yaml_elixir brings along.
      {:yamerl, "~> 0.10"},

      # Nous.Eval.Online.OTel.export/2 emits spans through the OpenTelemetry
      # API when the host application has it loaded.
      {:opentelemetry_api, "~> 1.4", optional: true},

      # Telemetry
      {:telemetry, "~> 1.2"},

      # Note: For Prometheus metrics, users can add {:prom_ex, "~> 1.11"} and
      # {:plug, "~> 1.20"} to their deps. Nous.PromEx.Plugin will
      # automatically be available.

      # Dev/Test
      # >= 0.34 for `mix docs --warnings-as-errors`, which the `docs` CI job runs.
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      # Security audit of mix.lock against the GitHub-sourced advisory DB —
      # run by the deps_audit CI job (`mix deps.audit`, alongside the built-in
      # `mix hex.audit` retirement and advisory check).
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      # optional (not only: :test) so the `~> 2.1` constraint reaches downstream
      # resolvers — Nous.PubSub integrates with phoenix_pubsub at runtime (guarded
      # by Code.ensure_loaded?), and apps that bring their own copy should see a
      # compatible-version requirement rather than a hidden test-only pin.
      {:phoenix_pubsub, "~> 2.1", optional: true},
      # Bypass = in-test HTTP server for exercising the streaming pipeline
      # without hitting real LLM endpoints. `only: :test`: nothing in :dev uses
      # Bypass, keeping plug_cowboy/cowboy/ranch out of :dev builds.
      {:bypass, "~> 2.1", only: :test},
      # Benchee = the bench/ scripts. Also in :test because
      # `bench/http_backend.exs` starts an in-process plug_cowboy server, and
      # plug_cowboy now only reaches the build through Bypass in :test:
      #
      #     MIX_ENV=test mix run bench/http_backend.exs
      {:benchee, "~> 1.3", only: [:dev, :test]}
    ]
  end

  defp docs do
    [
      main: "readme",
      assets: %{"examples/agent_dsl" => "agent_dsl", "images" => "images"},
      extras: [
        "README.md",
        "CHANGELOG.md",
        {"AGENTS.md", title: "AI Agent Guide (AGENTS.md)"},
        {"CONTRIBUTING.md", title: "Contributing"},

        # ExDoc resolves extra links by source basename. The directory README aliases
        # give each index a unique name while keeping the same source on GitHub.
        # Getting Started
        {"docs/documentation.md", filename: "docs_index", title: "Documentation Hub"},
        {"docs/getting-started.md", filename: "getting_started", title: "Getting Started Guide"},
        {"docs/guides/liveview-integration.md",
         filename: "liveview_integration", title: "Phoenix LiveView Integration"},
        {"docs/guides/sessions.md", filename: "sessions", title: "Supervised Sessions"},
        {"docs/guides/evaluation.md",
         filename: "evaluation", title: "Evaluation Framework Guide"},

        # Examples Overview
        {"examples/examples.md", filename: "examples_overview", title: "Examples Overview"},
        {"docs/guides/guides.md", filename: "guides_index", title: "All Guides"},

        # Livebook notebooks (ex_doc renders .livemd natively)
        {"notebooks/01_intro_to_nous.livemd",
         filename: "notebook_intro", title: "Livebook: Intro to Nous"},
        {"notebooks/02_tools_and_agents.livemd",
         filename: "notebook_tools", title: "Livebook: Tools & Agents"},
        {"notebooks/03_rag_knowledge_base.livemd",
         filename: "notebook_rag", title: "Livebook: RAG & Knowledge Base"},

        # Production Guides
        {"docs/guides/agent_definitions.md",
         filename: "agent_definitions", title: "Named Agents and MCP Tools"},
        {"docs/guides/skills.md", filename: "skills", title: "Skills Guide"},
        {"docs/guides/hooks.md", filename: "hooks", title: "Hooks Guide"},
        {"docs/guides/code_mode.md", filename: "code_mode", title: "Code Mode Guide"},
        {"docs/guides/best_practices.md",
         filename: "best_practices", title: "Production Best Practices"},
        {"docs/guides/tool_development.md",
         filename: "tool_development", title: "Tool Development Guide"},
        {"docs/guides/troubleshooting.md",
         filename: "troubleshooting", title: "Troubleshooting Guide"},
        {"docs/guides/migration_guide.md", filename: "migration_guide", title: "Migration Guide"},
        {"docs/guides/profiles.md", filename: "profiles", title: "Profiles & Optimization Guide"},
        {"docs/guides/eval_simulation.md",
         filename: "eval_simulation", title: "Simulated Users Guide"},
        {"docs/guides/online_eval.md", filename: "online_eval", title: "Online Evaluation Guide"},
        {"docs/guides/structured_output.md",
         filename: "structured_output", title: "Structured Output Guide"},
        {"docs/guides/workflows.md", filename: "workflows", title: "Workflow Engine Guide"},
        {"docs/guides/memory.md", filename: "memory", title: "Memory System Guide"},
        {"docs/guides/context.md", filename: "context", title: "Context & Dependencies Guide"},
        {"docs/guides/transcript.md", filename: "transcript", title: "Transcripts & Compaction"},
        {"docs/guides/knowledge_base.md",
         filename: "knowledge_base", title: "Knowledge Base Guide"},
        {"docs/guides/permissions.md",
         filename: "permissions", title: "Permissions & Guardrails Guide"},
        {"docs/guides/observability.md",
         filename: "observability", title: "Observability & Telemetry Guide"},

        # Orchestration & Multi-Agent
        {"docs/guides/teams.md", filename: "teams", title: "Multi-Agent Teams Guide"},
        {"docs/guides/decisions.md", filename: "decisions", title: "Decision Graph Guide"},
        {"docs/guides/research.md", filename: "research", title: "Deep Research Guide"},

        # Providers & Backends
        {"docs/guides/providers.md", filename: "providers", title: "Providers Overview"},
        {"docs/guides/custom_providers.md",
         filename: "custom_providers", title: "Custom Providers Guide"},
        {"docs/guides/http_backends.md", filename: "http_backends", title: "HTTP Backends Guide"},
        {"docs/guides/vertex_ai_setup.md",
         filename: "vertex_ai_setup", title: "Vertex AI Setup Guide"},
        {"docs/guides/fallback.md", filename: "fallback", title: "Fallback Chains Guide"},
        {"docs/guides/decision_models.md",
         filename: "decision_models", title: "Decision Models Guide"},
        {"docs/guides/decision_guard.md",
         filename: "decision_guard", title: "DecisionGuard Guide"},

        # Design Documents
        {"docs/design/llm_council_design.md",
         filename: "council_design", title: "LLM Council Design (Proposal)"},
        {"docs/design/decision_models_adr.md",
         filename: "decision_models_adr", title: "Decision Models: Architecture Decisions"},
        {"docs/benchmarks/http_backend.md",
         filename: "http_backend_benchmark", title: "HTTP Backend Benchmark"}
      ],
      source_ref: "v#{@version}",
      source_url: @source_url,
      # Internal modules (`@moduledoc false`). AGENTS.md's "What NOT to use"
      # section and older CHANGELOG entries name them in code style; without
      # this, ExDoc tries to autolink each one and warns "references module
      # ... but it is hidden". This list is the single place the hidden set is
      # spelled out — if you hide a module and mention it in prose, add it
      # here; if you un-hide one, remove it and the warning tells you where
      # the stale reference is.
      skip_code_autolink_to: [
        "Nous.AgentRunner.IterationLoop",
        "Nous.AgentRunner.PromptAssembly",
        "Nous.AgentRunner.RequestDispatch",
        "Nous.AgentRunner.Routing",
        "Nous.AgentRunner.Streaming",
        "Nous.AgentRunner.ToolExecution",
        "Nous.AgentRunner.ToolInvocation",
        "Nous.AgentRunner.Instrumentation",
        "Nous.Application",
        "Nous.CallerLookup",
        "Nous.CodeRuntime.JS.Bridge",
        "Nous.CodeRuntime.JS.Prelude",
        "Nous.CodeRuntime.JS.Session",
        "Nous.DecisionModel.Backend.HTTP",
        "Nous.DecisionModel.OrderedObject",
        "Nous.DecisionModel.SystemOneWire",
        "Nous.Eval.Budget",
        "Nous.Eval.CLI",
        "Nous.Eval.Runner",
        "Nous.Eval.Scorers.Args",
        "Nous.Eval.Scorers.Judge.Prompt",
        "Nous.Eval.Scorers.Judge.Scale",
        "Nous.Eval.Scorers.Options",
        "Nous.Eval.Scorers.Trajectory.Matcher",
        "Nous.Eval.Stats.Guards",
        "Nous.Eval.Trace.Collector",
        "Nous.Eval.Trace.Collector.TableOwner",
        "Nous.Eval.Online.Redaction",
        # Removed in 0.20.0; named only by older CHANGELOG entries.
        "Nous.Eval.run!/2",
        "Nous.Eval.run_ab/2",
        "Nous.Fence",
        "Nous.JSON",
        "Nous.KnowledgeBase.LinkScope",
        "Nous.Message.Codec",
        "Nous.OutputSchema.UseMacro",
        "Nous.Persistence.ETS.TableOwner",
        "Nous.Telemetry.RunScope",
        "Nous.Util",
        "Nous.Workflow.Checkpoint.ETS.TableOwner",
        "Nous.Workflow.Engine.Executor",
        "Nous.Workflow.Engine.ParallelExecutor",
        "Nous.Workflow.Engine.StateMerger"
      ],
      groups_for_extras: [
        "Start here": [
          "README.md",
          "docs/getting-started.md",
          "docs/guides/liveview-integration.md",
          "docs/guides/sessions.md",
          "docs/guides/evaluation.md",
          "docs/guides/guides.md"
        ],
        "Run an agent in production": [
          "docs/guides/agent_definitions.md",
          "docs/guides/tool_development.md",
          "docs/guides/context.md",
          "docs/guides/structured_output.md",
          "docs/guides/permissions.md",
          "docs/guides/observability.md",
          "docs/guides/transcript.md",
          "docs/guides/best_practices.md",
          "docs/guides/troubleshooting.md",
          "docs/guides/migration_guide.md"
        ],
        "Extend an agent": [
          "docs/guides/memory.md",
          "docs/guides/hooks.md",
          "docs/guides/skills.md",
          "docs/guides/code_mode.md",
          "docs/guides/workflows.md",
          "docs/guides/teams.md",
          "docs/guides/decisions.md",
          "docs/guides/research.md",
          "docs/guides/knowledge_base.md"
        ],
        "Advanced evaluation": [
          "docs/guides/profiles.md",
          "docs/guides/eval_simulation.md",
          "docs/guides/online_eval.md"
        ],
        "Providers and backends": [
          "docs/guides/providers.md",
          "docs/guides/custom_providers.md",
          "docs/guides/http_backends.md",
          "docs/guides/vertex_ai_setup.md",
          "docs/guides/fallback.md",
          "docs/guides/decision_models.md",
          "docs/guides/decision_guard.md"
        ],
        "Examples and notebooks": [~r"^examples/", ~r"^notebooks/"],
        Design: [~r"^docs/design/", ~r"^docs/benchmarks/"],
        Reference: ["docs/documentation.md", "CHANGELOG.md", "AGENTS.md", "CONTRIBUTING.md"]
      ],
      # First matching group wins, in this order, so a prefix that must not
      # swallow a module claimed by a later group carries a negative lookahead.
      # A new public module under an existing namespace needs no edit here.
      groups_for_modules: [
        "Core API": [
          ~r/^Nous$/,
          ~r/^Nous\.Agent(\.|$)/,
          ~r/^Nous\.(DSL|ReActAgent|Transcript|LLM|RunContext)$/
        ],
        # Keep public types and linked protocol examples reachable from their callers.
        "Supporting types and internals": [
          Nous.Workflow.Compiler,
          Nous.HTTP.Buffer,
          Nous.Providers.HTTP.JSONArrayParser,
          Nous.StreamNormalizer.ToolCallAccumulator,
          Nous.Sandbox.RunnerFailureRule,
          Nous.Profile.Applied,
          Nous.Spill.Locator
        ],
        "Agent Implementations": [~r/^Nous\.Agents\.(?!KnowledgeBase)/],
        "Agent Execution": [~r/^Nous\.(AgentRunner|AgentServer)(\.|$)/],
        "Model Configuration": [
          ~r/^Nous\.(Model|ModelDispatcher|Fallback|Router)(\.|$)/
        ],
        "Decision Models": [~r/^Nous\.DecisionModel(\.|$)/],
        Providers: [~r/^Nous\.Providers?(\.|$)/],
        "Messages & Streaming": [~r/^Nous\.(Messages?|StreamNormalizer)(\.|$)/],
        "HTTP Backends": [~r/^Nous\.HTTP\./],
        "Tool System": [
          ~r/^Nous\.(Tool|ToolSchema|ToolExecutor|ToolCall)$/,
          ~r/^Nous\.Tool\.(?!Testing)/,
          ~r/^Nous\.MCP(\.|$)/
        ],
        "Structured Output": [~r/^Nous\.OutputSchema(\.|$)/],
        "Research Tools": [
          ~r/^Nous\.Tools\.(WebFetch|Summarize|SearchScrape|TavilySearch|BraveSearch|ResearchNotes)$/,
          ~r/^Nous\.Tools\.Search\./
        ],
        "Coding Tools": [~r/^Nous\.Tools\.(Bash|File\w+|TodoTools|Env)$/],
        "Utility Tools": [~r/^Nous\.Tools\./],
        Testing: [~r/^Nous\.Tool\.Testing$/],
        Templates: [~r/^Nous\.PromptTemplate$/],
        "Data Types": [~r/^Nous\.(Types|Usage)(\.|$)/],
        Infrastructure: [~r/^Nous\.(Telemetry|PromEx|Errors)(\.|$)/, ~r/^Nous\.CanonicalJSON$/],
        Evaluation: [
          ~r/^Nous\.Eval(\.(?!Scor|JudgeCalibration|Stats|Store|Codec|Profile|Optimizer|Guard|Simulator|Online)|$)/
        ],
        "Evaluation: Scorers": [~r/^Nous\.Eval\.(Scor|JudgeCalibration)/],
        "Evaluation: Statistics & Storage": [~r/^Nous\.Eval\.(Stats|Store|Codec)(\.|$)/],
        Profiles: [~r/^Nous\.Profile(\.|$)/, ~r/^Nous\.Eval\.(Profile|Optimizer)/],
        "Evaluation: Guards, Simulation & Online": [
          ~r/^Nous\.Eval\.(Guard|Simulator|Online)(\.|$)/
        ],
        "Hooks System": [~r/^Nous\.Hook(\.|$)/],
        "Skills System": [~r/^Nous\.Skills?(\.|$)/, ~r/^Nous\.Plugins\.Skills$/],
        "Plugin System": [~r/^Nous\.Plugin$/, ~r/^Nous\.Plugins\.(?!KnowledgeBase)/],
        "Multi-Agent (Teams)": [~r/^Nous\.Teams(\.|$)/],
        "Decision Graph": [~r/^Nous\.Decisions(\.|$)/],
        Memory: [~r/^Nous\.Memory(\.|$)/],
        PubSub: [~r/^Nous\.PubSub(\.|$)/],
        Persistence: [~r/^Nous\.Persistence(\.|$)/],
        Supervision: [~r/^Nous\.(AgentRegistry|AgentDynamicSupervisor)$/],
        Research: [~r/^Nous\.Research(\.|$)/],
        Session: [~r/^Nous\.Session(\.|$)/],
        "Code Mode": [~r/^Nous\.(CodeMode|CodeRuntime)(\.|$)/],
        "Permissions & Security": [
          ~r/^Nous\.(Permissions|Sandbox)(\.|$)/,
          ~r/^Nous\.(PathGuard|UrlGuard)$/
        ],
        "Tool Result Spill": [~r/^Nous\.Spill(\.|$)/],
        "Knowledge Base": [
          ~r/^Nous\.KnowledgeBase(\.|$)/,
          ~r/^Nous\.Plugins\.KnowledgeBase$/,
          ~r/^Nous\.Agents\.KnowledgeBaseAgent$/
        ],
        "Workflow Engine": [~r/^Nous\.Workflow(\.|$)/],
        "Mix Tasks": [~r/^Mix\.Tasks\./]
      ]
    ]
  end

  defp package do
    [
      # Explicit files list — exclude `priv/plts/` (dialyzer artifacts) which
      # the default Hex package set would otherwise bundle, bloating the
      # tarball by 100MB+.
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE CHANGELOG.md AGENTS.md),
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/master/CHANGELOG.md"
      }
    ]
  end
end
