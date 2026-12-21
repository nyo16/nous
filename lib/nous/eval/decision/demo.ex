defmodule Nous.Eval.Decision.Demo do
  @moduledoc false

  alias Nous.CanonicalJSON

  # Illustrative observations, not measured performance of any provider.
  # Each row is {id, expected team, old P(billing), new P(billing)}.
  @tickets [
    {"double-charge", "support", 0.99, 0.66},
    {"invoice-copy", "billing", 0.98, 0.97},
    {"card-declined", "billing", 0.04, 0.96},
    {"account-locked", "support", 0.12, 0.03},
    {"login-reset", "support", 0.05, 0.04},
    {"trial-extension", "support", 0.80, 0.80}
  ]

  def recordings, do: {recording(2, "team-names"), recording(3, "team-rules")}

  defp recording(index, rubric) do
    cases =
      for {id, expected, _, _} = ticket <- @tickets do
        billing = elem(ticket, index)
        other = Float.round(1.0 - billing, 2)
        revision = CanonicalJSON.hash(id)

        %{
          "id" => id,
          "revision" => revision,
          "rendered" => revision,
          "group" => id,
          "split" => "tune",
          "expected" => [expected],
          "coverage" => "full",
          "failure" => nil,
          "choice" => if(billing > other, do: "billing", else: "support"),
          "probabilities" => [billing, other],
          "confidence" => abs(billing - other),
          "duration_us" => 1000,
          "attempts" => [%{}]
        }
      end

    %{
      "schema" => "nous.decision/1",
      "backend" => "illustration",
      "model" => "demo",
      "deployment" => nil,
      "question" => "team",
      "options" => ["billing", "support"],
      "rubric" => CanonicalJSON.hash(rubric),
      "cases" => cases
    }
  end
end
