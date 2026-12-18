defmodule Nous.Eval.SQLite.MixProject do
  use Mix.Project

  @source "https://github.com/nyo16/nous"

  def project do
    [
      app: :nous_eval_sqlite,
      version: "0.23.0",
      elixir: "~> 1.18",
      description: "SQLite storage for Nous Eval",
      source_url: @source,
      package: [
        files: ~w(lib mix.exs README.md LICENSE),
        licenses: ["Apache-2.0"],
        links: %{"GitHub" => @source <> "/tree/master/packages/nous_eval_sqlite"}
      ],
      docs: [
        main: "readme",
        extras: ["README.md"],
        source_url_pattern: @source <> "/blob/v0.23.0/packages/nous_eval_sqlite/%{path}#L%{line}"
      ],
      dialyzer: [plt_add_apps: [:mix, :ex_unit]],
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    local = if System.get_env("NOUS_LOCAL") == "1", do: [path: "../nous_eval"], else: []

    [
      {:nous_eval, "~> 0.23.0", local},
      {:exqlite, "~> 0.43"},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end
end
