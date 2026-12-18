defmodule NousConsumer.MixProject do
  use Mix.Project

  def project do
    [app: :nous_consumer, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
  end

  defp deps do
    sqlite = {:exqlite, "~> 0.43"}
    duckdb = {:duckdbex, "~> 0.7"}
    current = {:nous, path: "../nous"}

    case System.fetch_env!("NOUS_DRIVERS") do
      "legacy" -> [{:nous, "== 0.22.0"}, sqlite, duckdb]
      "none" -> [current]
      "sqlite" -> [current, sqlite]
      "duckdb" -> [current, duckdb]
      "both" -> [current, sqlite, duckdb]
    end
  end
end
