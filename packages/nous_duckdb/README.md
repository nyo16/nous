# Nous.DuckDB

DuckDB memory and decision graph storage for Nous. Install the adapter in the application that opens the database:

```elixir
{:nous_duckdb, "~> 0.23.0"}
```

This brings in `:nous` and `:duckdbex`. Keep the existing store modules (`Nous.Memory.Store.DuckDB` and `Nous.Decisions.Store.DuckDB`) and database path when upgrading from Nous 0.22. No data conversion is required.

See the [memory guide](https://hexdocs.pm/nous/memory.html) and [decision graph guide](https://hexdocs.pm/nous/decisions.html) for configuration. No Eval dependency is required.
