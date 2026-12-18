# Nous.SQLite

SQLite memory storage for Nous. Install the adapter in the application that opens the database:

```elixir
{:nous_sqlite, "~> 0.23.0"}
```

This brings in `:nous` and `:exqlite`. Keep the existing store module (`Nous.Memory.Store.SQLite`) and database path when upgrading from Nous 0.22. No data conversion is required.

See the [memory guide](https://hexdocs.pm/nous/memory.html) for configuration. No Eval dependency is required.
