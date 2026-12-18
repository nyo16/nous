Code.require_file("../../examples/eval/basic.exs", __DIR__)

defmodule Nous.Docs.ApiReferenceTest do
  @moduledoc """
  Regression guard against semantic documentation drift.

  `mix docs` and `mix compile` both pass on documentation that names functions
  which no longer exist: nothing in the toolchain reads `examples/` or the
  ```elixir fences in the guides. That is how a release ships `result.usage`
  fields, `AgentServer.subscribe/1` calls and `generate_output/2` snippets that
  raise the moment a reader runs them.

  This test closes that hole statically. It does not evaluate any snippet — it
  parses them and resolves every `Nous.*` remote call, agent constructor option
  and struct literal against the loaded beam, including in Livebook notebooks.
  """
  use ExUnit.Case, async: true

  alias Nous.DocSnippets

  # Deliberate fragments only, keyed by the opening fence's line. Snippets
  # intended to be pasted and run must parse without exceptions.
  @allowlist [
    {"docs/guides/custom_providers.md", 278,
     "bare `base_url:` option values contrasting correct vs missing /v1"},
    {"docs/guides/hooks.md", 243, "bare `matcher:` option values, one per matching mode"},
    {"docs/guides/observability.md", 492, "bare mix.exs dep tuples, shown outside the deps list"},
    {"docs/guides/research.md", 128,
     "bare `search_tool:` option value, shown outside its opts list"},
    {"docs/guides/workflows.md", 62, "leading-`|>` Workflow builder fragment"},
    {"docs/guides/workflows.md", 96, "leading-`|>` Workflow builder fragment"},
    {"docs/guides/workflows.md", 109, "leading-`|>` Workflow builder fragment"},
    {"docs/guides/workflows.md", 142, "leading-`|>` Workflow builder fragment"},
    {"docs/guides/workflows.md", 188, "leading-`|>` Workflow builder fragment"}
  ]

  setup_all do
    {parse_errors, issues} =
      Enum.reduce(DocSnippets.snippets(), {[], []}, fn snippet, {errors, issues} ->
        case DocSnippets.check(snippet) do
          {:ok, found} ->
            {errors, found ++ issues}

          {:parse_error, message} ->
            error = %{file: snippet.file, line: snippet.line, message: message}
            {[error | errors], issues}
        end
      end)

    %{parse_errors: parse_errors, issues: issues}
  end

  test "every documented snippet parses, or is allowlisted with a reason", context do
    allowed = MapSet.new(@allowlist, fn {file, line, _reason} -> {file, line} end)
    failures = Enum.reject(context.parse_errors, &MapSet.member?(allowed, {&1.file, &1.line}))

    assert failures == [],
           DocSnippets.format(
             "Documentation snippets that do not parse and are not allowlisted",
             failures
           )
  end

  test "documented Nous symbols and agent options exist", %{issues: issues} do
    assert issues == [],
           DocSnippets.format("Unresolved Nous symbols or agent options in documentation", issues)
  end

  test "constructor options are checked through aliases and pipes without evaluating snippets" do
    code = """
    alias Nous.Agent, as: Builder
    Nous.new(model, temperature: 0.5, model_settings: %{temperature: 0.5})
    model |> Builder.new([deps: %{}, tools: [], bad_key: raise("never evaluate")])
    Nous.Agent.new(model, dynamic_options)
    """

    assert {:ok, issues} = DocSnippets.check(%{file: "options.livemd", line: 10, code: code})

    assert Enum.sort(Enum.map(issues, &{&1.line, &1.message})) == [
             {11, "Nous.new/2 does not accept option :temperature"},
             {12, "Nous.Agent.new/2 does not accept option :bad_key"},
             {12, "Nous.Agent.new/2 does not accept option :deps"}
           ]
  end

  test "every relative markdown link and anchor resolves" do
    issues = Enum.flat_map(DocSnippets.markdown_files(), &DocSnippets.link_issues/1)

    assert issues == [], DocSnippets.format("Broken markdown links", issues)
  end

  test "the allowlist has no stale entries", %{parse_errors: parse_errors} do
    parse_failures = MapSet.new(parse_errors, &{&1.file, &1.line})

    stale =
      for {file, line, reason} <- @allowlist,
          not MapSet.member?(parse_failures, {file, line}),
          do: %{file: file, line: line, message: "allowlisted but parses fine — #{reason}"}

    assert stale == [],
           DocSnippets.format("Stale documentation allowlist entries", stale)
  end
end
