Code.require_file("offline.exs", __DIR__)
import Nous.DSL

coach =
  agent "Standup coach" do
    model "openai:gpt-4o-mini"
    prompt "Ask what I shipped, what's next, and what's blocked."
  end

NousExamples.Offline.run(coach)
