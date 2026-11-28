Code.require_file("offline.exs", __DIR__)
import Nous.DSL

calculator =
  agent "Trip calculator" do
    model "openai:gpt-4o-mini"
    instructions "Round distances to one decimal place."
    prompt "How many miles is a 42.2 km marathon?"

    tool miles(km: :number), fn km -> km * 0.621371 end
  end

NousExamples.Offline.run(calculator)
