defmodule Nous.Memory.SQLiteNamespaceScopeTest do
  use Nous.Memory.NamespaceScopeCase, store: Nous.Memory.Store.SQLite, tag: :sqlite
end
