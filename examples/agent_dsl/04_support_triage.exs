Code.require_file("offline.exs", __DIR__)
Code.require_file("support_fixture.exs", __DIR__)
import Nous.DSL
alias NousExamples.Support

triage =
  agent "Support triage", permissions: Support.read_only_memory() do
    model "anthropic:claude-sonnet-4-5"
    fallback ["openai:gpt-4o-mini"]
    mcp helpdesk: [:get_ticket], docs: [:search, :fetch]
    plugins [Nous.Plugins.Memory]
    instructions "Draft a reply in the user's preferred language and cite a source."
  end

Support.run(triage)
