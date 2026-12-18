defmodule Nous.Eval.MixProject do
  use Mix.Project

  @source "https://github.com/nyo16/nous"

  def project do
    [
      app: :nous_eval,
      version: "0.23.0",
      elixir: "~> 1.18",
      description: "Evaluation, traces, prompt optimization and profile tooling for Nous",
      source_url: @source,
      package: [
        files: ~w(lib mix.exs README.md LICENSE priv/test_support),
        licenses: ["Apache-2.0"],
        links: %{"GitHub" => @source <> "/tree/master/packages/nous_eval"}
      ],
      docs: [
        source_url_pattern: @source <> "/blob/v0.23.0/packages/nous_eval/%{path}#L%{line}",
        main: "readme",
        extras: [
          "README.md",
          "docs/guides/evaluation.md",
          "docs/guides/profiles.md",
          "docs/guides/eval_simulation.md",
          "docs/guides/online_eval.md"
        ],
        groups_for_modules: [
          Scorers: [~r/^Nous\.Eval\.(Scor|JudgeCalibration)/],
          "Statistics & storage": [~r/^Nous\.Eval\.(Stats|Store|Codec)/],
          Profiles: [~r/^Nous\.Eval\.(Profile|Optimizer)/],
          Guards: [~r/^Nous\.Eval\.Guard/],
          Simulation: [~r/^Nous\.Eval\.Simulator/],
          Online: [~r/^Nous\.Eval\.Online/]
        ],
        skip_code_autolink_to: ~w(Nous.Eval.Runner Nous.Eval.Trace.Collector)
      ],
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      dialyzer: [plt_add_apps: [:mix, :ex_unit]],
      deps: deps()
    ]
  end

  def application do
    [mod: {Nous.Eval.Application, []}, extra_applications: [:logger, :crypto]]
  end

  defp deps do
    local = if System.get_env("NOUS_LOCAL") == "1", do: [path: "../.."], else: []

    [
      {:nous, "~> 0.23.0", local},
      {:yaml_elixir, "~> 2.13"},
      {:telemetry, "~> 1.2"},
      {:opentelemetry_api, "~> 1.4", optional: true},
      {:bypass, "~> 2.1", only: :test},
      {:llama_cpp_ex, "~> 0.8.63", only: :test},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end
end
