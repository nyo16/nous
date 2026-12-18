defmodule NousConsumer.MixProject do
  use Mix.Project

  @packages ~w(nous nous_eval nous_sqlite nous_duckdb nous_eval_sqlite nous_eval_duckdb)a

  def project do
    [app: :nous_consumer, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
  end

  defp deps do
    case System.fetch_env!("NOUS_APPS") do
      "legacy" ->
        [{:nous, "== 0.22.0"}, {:duckdbex, "~> 0.7"}, {:exqlite, "~> 0.43"}]

      apps ->
        selected = String.split(apps)
        # Only the unpublished packages are substituted. Their sources must
        # come from the unpacked archives, not from the repository.
        for app <- @packages, to_string(app) in selected do
          {app, path: "../archives/#{app}", override: true}
        end
    end
  end
end
