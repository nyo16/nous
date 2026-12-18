# Nous.Eval.SQLite

SQLite storage for Nous Eval. Install the adapter in the application that opens the database:

```elixir
{:nous_eval_sqlite, "~> 0.23.0"}
```

This brings in `:nous_eval` and `:exqlite`. Keep the existing store module (`Nous.Eval.Store.SQLite`) and database path when upgrading from Nous 0.22. No data conversion is required.

Use `--store sqlite:eval.sqlite3` with [Nous Eval](https://hexdocs.pm/nous_eval/evaluation.html).
