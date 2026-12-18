defmodule Nous.Memory.DuckDBNamespaceScopeTest do
  use Nous.Memory.NamespaceScopeCase, store: Nous.Memory.Store.DuckDB, tag: :duckdb
end
