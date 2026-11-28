Code.require_file("offline.exs", __DIR__)
import Nous.DSL

reviewer =
  agent "Changelog reviewer" do
    model "openai:gpt-4o-mini"
    fallback ["anthropic:claude-sonnet-4-5", "ollama:qwen3"]
    tools [Nous.Tools.FileRead, Nous.Tools.FileGrep]
    instructions "Cite the file and line for each finding."
    prompt "Check the unreleased changelog against the implementation."
  end

NousExamples.Offline.run(reviewer, deps: %{workspace_root: Path.expand("../..", __DIR__)})
