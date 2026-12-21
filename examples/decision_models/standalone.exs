# Classify a ticket once, then change who handles duplicate charges.
# NOUS_DECISION_TEST_MODEL=/path/to/Clef-Flash-Q8_0.gguf mix run examples/decision_models/standalone.exs
# No chat model or API key. For a demo without weights: mix nous.eval.decision --demo

alias Nous.DecisionModel.Backend.LlamaCpp
alias Nous.Eval.Decision
alias Nous.Eval.Decision.Policy

path = System.fetch_env!("NOUS_DECISION_TEST_MODEL") |> Path.expand()

{:ok, _supervisor} =
  Supervisor.start_link([{LlamaCpp, name: :tickets, source: {:path, path}}],
    strategy: :one_for_one
  )

model = Nous.DecisionModel.parse("llamacpp:tickets", timeout: 120_000)

questions = [
  issue: [
    type: :choice,
    instructions: "What problem does the customer report?",
    criteria: [duplicate: "Charged twice", invoice: "Needs an invoice", other: "Mixed or unclear"]
  ]
]

cases = [
  %{id: "invoice-1", state: %{"ticket" => "Please send me a copy of my invoice."}},
  %{id: "charge-2", state: %{"ticket" => "I was charged twice for a single order."}}
]

# The classifier reports an issue; it never authorizes a refund.
routes = %{duplicate: :billing, invoice: :billing, other: :review}
old = Policy.new(:issue, routes: routes, threshold: 0.8, version: "v1")
new = Policy.new(:issue, routes: %{routes | duplicate: :support}, threshold: 0.8, version: "v2")

{:ok, recording} = Decision.record(cases, model, questions)
{:ok, report} = Decision.compare(recording, recording, baseline: old, candidate: new)
IO.puts(Decision.render(report))

# Explicit persistence only. Records omit ticket bodies but may contain sensitive labels.
if output = System.get_env("NOUS_DECISION_RECORDING") do
  :ok = Decision.save(recording, output)
end
