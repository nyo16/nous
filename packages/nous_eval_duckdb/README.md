# Nous.Eval.DuckDB

DuckDB storage and Parquet dataset ingestion for Nous Eval. Install the adapter in the application that opens the database:

```elixir
{:nous_eval_duckdb, "~> 0.23.0"}
```

This brings in `:nous_eval` and `:duckdbex`. Keep the existing `Nous.Eval.Store.DuckDB` module and database path when upgrading from Nous 0.22. No data conversion is required.

Use `--store duckdb:eval.duckdb` with [Nous Eval](https://hexdocs.pm/nous_eval/evaluation.html). This adapter also enables Parquet in `mix nous.eval.datasets.fetch`.
