if Code.ensure_loaded?(Exqlite) do
  defmodule Nous.Memory.Store.SQLiteConformanceTest do
    @moduledoc false
    # Ran nowhere before exqlite became a declared optional dep (audit D-M2):
    # the module was an `if Code.ensure_loaded?` ghost. First run surfaced a
    # removed exqlite API (`Sqlite3.bind/3` -> `bind/2`).
    use Nous.Memory.Store.Conformance, store: Nous.Memory.Store.SQLite, tag: :sqlite
  end

  defmodule Nous.Memory.Store.SQLiteVectorTest do
    use ExUnit.Case, async: true

    @moduletag :sqlite

    alias Nous.Memory.Entry
    alias Nous.Memory.Store.SQLite

    setup do
      {:ok, state} = SQLite.init([])
      %{state: state}
    end

    test "search_vector/3 ranks by cosine similarity and applies scope and limit", %{state: state} do
      near = Entry.new(%{content: "near", embedding: [1.0, 0.0], user_id: "u1"})
      far = Entry.new(%{content: "far", embedding: [0.0, 1.0], user_id: "u1"})
      other = Entry.new(%{content: "other user", embedding: [1.0, 0.0], user_id: "u2"})

      state =
        Enum.reduce([near, far, other], state, fn e, acc ->
          {:ok, acc} = SQLite.store(acc, e)
          acc
        end)

      assert {:ok, [{top, top_score}, {second, second_score}]} =
               SQLite.search_vector(state, [1.0, 0.0], scope: %{user_id: "u1"}, limit: 10)

      assert top.id == near.id
      assert second.id == far.id
      assert top_score > second_score

      assert {:ok, [{only, _}]} = SQLite.search_vector(state, [1.0, 0.0], limit: 1)
      assert only.id in [near.id, other.id]
    end

    test "search_vector/3 handles packed float32 blobs, legacy JSON blobs, min_score, and limit: 0",
         %{state: state} do
      packed = Entry.new(%{content: "packed winner", embedding: [0.9, 0.1], user_id: "u1"})
      weak = Entry.new(%{content: "weak match", embedding: [0.1, 0.9], user_id: "u1"})

      {:ok, state} = SQLite.store(state, packed)
      {:ok, state} = SQLite.store(state, weak)

      # Insert a legacy JSON-encoded embedding directly to prove read compatibility.
      legacy_id = "legacy-json-1"
      now = DateTime.to_iso8601(DateTime.utc_now())

      {:ok, stmt} =
        Exqlite.Sqlite3.prepare(
          state,
          """
          INSERT INTO memories (id, content, type, importance, evergreen, embedding,
            user_id, metadata_json, access_count, created_at, updated_at, last_accessed_at)
          VALUES (?1, ?2, 'semantic', 0.5, 0, ?3, 'u1', '{}', 0, ?4, ?4, ?4)
          """
        )

      :ok = Exqlite.Sqlite3.bind(stmt, [legacy_id, "legacy exact", JSON.encode!([1.0, 0.0]), now])
      :done = Exqlite.Sqlite3.step(state, stmt)
      :ok = Exqlite.Sqlite3.release(state, stmt)

      assert {:ok, fetched_legacy} = SQLite.fetch(state, legacy_id)
      assert fetched_legacy.embedding == [1.0, 0.0]

      assert {:ok, [{first, s1}, {second, s2}]} =
               SQLite.search_vector(state, [1.0, 0.0],
                 scope: %{user_id: "u1"},
                 min_score: 0.5,
                 limit: 2
               )

      assert first.id == legacy_id
      assert second.id == packed.id
      assert s1 > s2
      assert s2 >= 0.5

      assert {:ok, []} = SQLite.search_vector(state, [1.0, 0.0], limit: 0)
    end

    test "search_vector/3 handles zero-norm, mismatched dims, empty [], and corrupt/NaN/misaligned blobs",
         %{state: state} do
      valid = Entry.new(%{content: "valid", embedding: [1.0, 0.0], user_id: "u1"})
      zero = Entry.new(%{content: "zero", embedding: [0.0, 0.0], user_id: "u1"})
      dim3 = Entry.new(%{content: "dim3", embedding: [1.0, 0.0, 0.0], user_id: "u1"})
      empty = Entry.new(%{content: "empty", embedding: [], user_id: "u1"})

      state =
        Enum.reduce([valid, zero, dim3, empty], state, fn e, acc ->
          {:ok, acc} = SQLite.store(acc, e)
          acc
        end)

      now = DateTime.to_iso8601(DateTime.utc_now())

      corrupt_rows = [
        {"nan-row", {:blob, <<0x00, "F32", 0, 0, 192, 127, 0, 0, 128, 63>>}},
        {"inf-row", {:blob, <<0x00, "F32", 0, 0, 128, 127, 0, 0, 128, 63>>}},
        {"misaligned-row", {:blob, <<0x00, "F32", 1, 2, 3>>}},
        {"json-obj-row", ~s({"not":"a_list"})},
        {"json-bad-elem", ~s([1.0, "bad"])},
        {"json-malformed", "{not valid json"}
      ]

      for {id, blob} <- corrupt_rows do
        {:ok, stmt} =
          Exqlite.Sqlite3.prepare(
            state,
            """
            INSERT INTO memories (id, content, type, importance, evergreen, embedding,
              user_id, metadata_json, access_count, created_at, updated_at, last_accessed_at)
            VALUES (?1, ?2, 'semantic', 0.5, 0, ?3, 'u1', '{}', 0, ?4, ?4, ?4)
            """
          )

        :ok = Exqlite.Sqlite3.bind(stmt, [id, id, blob, now])
        :done = Exqlite.Sqlite3.step(state, stmt)
        :ok = Exqlite.Sqlite3.release(state, stmt)
      end

      # Valid query still returns valid match at top without crashing on corrupt rows
      assert {:ok, [{top, score}]} =
               SQLite.search_vector(state, [1.0, 0.0],
                 scope: %{user_id: "u1"},
                 min_score: 0.5,
                 limit: 10
               )

      assert top.id == valid.id
      assert_in_delta score, 1.0, 1.0e-5

      # Zero-norm and empty query vectors return 0.0 scores safely
      assert {:ok, zero_results} =
               SQLite.search_vector(state, [0.0, 0.0], scope: %{user_id: "u1"}, limit: 10)

      assert Enum.all?(zero_results, fn {_entry, s} -> s == 0.0 end)

      assert {:ok, empty_results} =
               SQLite.search_vector(state, [], scope: %{user_id: "u1"}, limit: 10)

      assert Enum.all?(empty_results, fn {_entry, s} -> s == 0.0 end)

      # Corrupt rows fetch cleanly with nil embedding
      for {id, _} <- corrupt_rows do
        assert {:ok, entry} = SQLite.fetch(state, id)
        assert entry.embedding == nil
      end
    end
  end
end
