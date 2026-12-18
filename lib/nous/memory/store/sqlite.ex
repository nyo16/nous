if Code.ensure_loaded?(Exqlite) do
  defmodule Nous.Memory.Store.SQLite do
    @moduledoc """
    SQLite-backed memory store using Exqlite.

    Uses FTS5 for full-text search and stores embeddings as packed float32 binary
    blobs (falling back to legacy JSON-encoded embeddings on read).
    Vector search is implemented via in-Elixir cosine similarity computation.

    ## Options

      * `:path` - database file path (default: `":memory:"`)
    """

    @behaviour Nous.Memory.Store

    require Logger

    alias Nous.Memory.Entry

    @create_memories """
    CREATE TABLE IF NOT EXISTS memories (
      id TEXT PRIMARY KEY,
      content TEXT NOT NULL,
      type TEXT NOT NULL DEFAULT 'semantic',
      importance REAL NOT NULL DEFAULT 0.5,
      evergreen INTEGER NOT NULL DEFAULT 0,
      embedding BLOB,
      agent_id TEXT,
      session_id TEXT,
      user_id TEXT,
      namespace TEXT,
      metadata_json TEXT DEFAULT '{}',
      access_count INTEGER NOT NULL DEFAULT 0,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      last_accessed_at TEXT NOT NULL
    )
    """

    @create_fts """
    CREATE VIRTUAL TABLE IF NOT EXISTS memories_fts USING fts5(
      id UNINDEXED, content, tokenize='porter unicode61'
    )
    """

    @create_idx_agent "CREATE INDEX IF NOT EXISTS idx_memories_agent_created ON memories(agent_id, created_at)"
    @create_idx_user "CREATE INDEX IF NOT EXISTS idx_memories_user_created ON memories(user_id, created_at)"
    @create_idx_session "CREATE INDEX IF NOT EXISTS idx_memories_session_created ON memories(session_id, created_at)"

    # 4-byte magic prefix for packed IEEE-754 little-endian float32 embeddings.
    # Starts with a NUL byte so it can never collide with legacy UTF-8 JSON text.
    @embedding_magic <<0x00, "F32">>
    @hydrate_batch_size 500
    @backfill_batch_size 128

    # FTS5 rowids are independent of memories.rowid (updates can reinsert an
    # FTS row, and VACUUM can renumber ordinary tables). Index the actual ids.
    # The presence of the legacy table marks a committed backfill without
    # claiming the database-wide user_version, which may belong to the host.
    @migration """
    CREATE TABLE nous_memory_legacy_embeddings (id TEXT PRIMARY KEY, embedding BLOB);
    CREATE TABLE memories_fts_rows (fts_rowid INTEGER PRIMARY KEY, id TEXT);
    CREATE INDEX idx_memories_fts_rows_id ON memories_fts_rows(id);
    INSERT INTO memories_fts_rows SELECT rowid, id FROM memories_fts;
    """

    # Preserve original JSON precision for rollback only while the corresponding
    # embedding exists. Erasing or replacing a memory also erases its backup.
    @cleanup_legacy """
    CREATE TRIGGER nous_memory_legacy_delete AFTER DELETE ON memories BEGIN
      DELETE FROM nous_memory_legacy_embeddings WHERE id = old.id;
    END;
    CREATE TRIGGER nous_memory_legacy_update AFTER UPDATE OF embedding, id ON memories BEGIN
      DELETE FROM nous_memory_legacy_embeddings WHERE id = old.id;
    END;
    """

    @impl true
    def init(opts) do
      path = Keyword.get(opts, :path, ":memory:")

      with {:ok, conn} <-
             Nous.StoreFile.open(path, &Exqlite.Sqlite3.open/1, &Exqlite.Sqlite3.close/1) do
        case setup(conn) do
          {:ok, _} = ok ->
            ok

          {:error, _} = error ->
            Exqlite.Sqlite3.close(conn)
            error
        end
      end
    end

    defp setup(conn) do
      with :ok <- Exqlite.Sqlite3.execute(conn, @create_memories),
           :ok <- Exqlite.Sqlite3.execute(conn, @create_fts),
           :ok <- Exqlite.Sqlite3.execute(conn, @create_idx_agent),
           :ok <- Exqlite.Sqlite3.execute(conn, @create_idx_user),
           :ok <- Exqlite.Sqlite3.execute(conn, @create_idx_session) do
        transaction(conn, fn ->
          marker = "SELECT 1 FROM sqlite_schema WHERE name = 'nous_memory_legacy_embeddings'"

          case query_all(conn, marker, []) do
            {:ok, [], _} ->
              with :ok <- Exqlite.Sqlite3.execute(conn, @migration),
                   :ok <- backfill(conn, nil),
                   :ok <- Exqlite.Sqlite3.execute(conn, @cleanup_legacy) do
                {:ok, conn}
              end

            {:ok, [[1]], _} ->
              {:ok, conn}

            {:error, _} = error ->
              error
          end
        end)
      end
    end

    defp backfill(conn, cursor) do
      {where, params} = if is_nil(cursor), do: {"", []}, else: {"rowid > ?1 AND", [cursor]}

      sql = """
      SELECT rowid, embedding FROM memories WHERE #{where}
        embedding IS NOT NULL AND substr(CAST(embedding AS BLOB), 1, 4) != X'00463332'
      ORDER BY rowid LIMIT #{@backfill_batch_size}
      """

      with {:ok, rows, _} <- query_all(conn, sql, params) do
        case Enum.reduce_while(rows, nil, &backfill_row(conn, &1, &2)) do
          nil -> :ok
          {:error, _} = error -> error
          last -> backfill(conn, last)
        end
      end
    end

    defp backfill_row(conn, [rowid, raw], _cursor) do
      embedding = if is_binary(raw), do: decode_embedding(raw)

      if is_list(embedding) and Enum.all?(embedding, &(abs(&1) <= 3.4028234663852886e38)) do
        save = """
        INSERT INTO nous_memory_legacy_embeddings (id, embedding)
        SELECT id, embedding FROM memories WHERE rowid = ?1
        """

        update = "UPDATE memories SET embedding = ?1 WHERE rowid = ?2"

        with :ok <- execute_bound(conn, save, [rowid]),
             :ok <- execute_bound(conn, update, [encode_embedding(embedding), rowid]) do
          {:cont, rowid}
        else
          {:error, _} = error -> {:halt, error}
        end
      else
        {:cont, rowid}
      end
    end

    @impl true
    def store(conn, %Entry{} = entry) do
      sql = """
      INSERT INTO memories (id, content, type, importance, evergreen, embedding,
        agent_id, session_id, user_id, namespace, metadata_json, access_count,
        created_at, updated_at, last_accessed_at)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)
      """

      params = [
        entry.id,
        entry.content,
        to_string(entry.type),
        entry.importance,
        bool_to_int(entry.evergreen),
        encode_embedding(entry.embedding),
        entry.agent_id,
        entry.session_id,
        entry.user_id,
        entry.namespace,
        JSON.encode!(entry.metadata || %{}),
        entry.access_count,
        datetime_to_iso(entry.created_at),
        datetime_to_iso(entry.updated_at),
        datetime_to_iso(entry.last_accessed_at)
      ]

      # Wrap the two writes in a transaction so a crash mid-write (or an
      # FTS insert failure) doesn't leave a row in `memories` without its
      # corresponding row in `memories_fts` - which would silently appear
      # in `list/2` but not in `recall/2`.
      transaction(conn, fn ->
        with :ok <- execute_bound(conn, sql, params),
             :ok <- insert_fts(conn, entry.id, entry.content) do
          {:ok, conn}
        end
      end)
    end

    @impl true
    def fetch(conn, id) do
      sql = "SELECT * FROM memories WHERE id = ?1"

      with {:ok, stmt} <- Exqlite.Sqlite3.prepare(conn, sql),
           :ok <- Exqlite.Sqlite3.bind(stmt, [id]) do
        # step/2 also returns {:error, reason} (e.g. :busy); the statement is
        # released on every branch so an error cannot leak it.
        result =
          case Exqlite.Sqlite3.step(conn, stmt) do
            {:row, row} ->
              {:ok, columns} = Exqlite.Sqlite3.columns(conn, stmt)
              {:ok, row_to_entry(columns, row)}

            :done ->
              {:error, :not_found}

            {:error, _} = error ->
              error
          end

        Exqlite.Sqlite3.release(conn, stmt)
        result
      end
    end

    @impl true
    def delete(conn, id) do
      transaction(conn, fn ->
        with :ok <- execute_bound(conn, "DELETE FROM memories WHERE id = ?1", [id]),
             :ok <- delete_fts(conn, id) do
          {:ok, conn}
        end
      end)
    end

    @impl true
    def update(conn, id, updates) when is_map(updates) do
      case fetch(conn, id) do
        {:ok, entry} ->
          now = DateTime.utc_now()
          updates = Map.put(updates, :updated_at, now)
          updated = struct(entry, updates)

          set_clauses =
            updates
            |> Map.keys()
            |> Enum.map(&field_to_column/1)
            |> Enum.with_index(1)
            |> Enum.map(fn {col, idx} -> "#{col} = ?#{idx}" end)
            |> Enum.join(", ")

          params =
            updates
            |> Map.keys()
            |> Enum.map(fn key -> encode_field(key, Map.get(updated, key)) end)

          sql = "UPDATE memories SET #{set_clauses} WHERE id = ?#{map_size(updates) + 1}"
          params = params ++ [id]

          transaction(conn, fn ->
            with :ok <- execute_bound(conn, sql, params),
                 :ok <- update_fts(conn, id, updated, updates) do
              {:ok, conn}
            end
          end)

        error ->
          error
      end
    end

    # Run `fun` inside a SQLite transaction. Commits on {:ok, _}, rolls
    # back on anything else. Mid-statement crashes leave no partial writes.
    defp transaction(conn, fun) when is_function(fun, 0) do
      with :ok <- Exqlite.Sqlite3.execute(conn, "BEGIN") do
        try do
          with {:ok, _} = ok <- fun.(),
               :ok <- Exqlite.Sqlite3.execute(conn, "COMMIT") do
            ok
          else
            error ->
              _ = Exqlite.Sqlite3.execute(conn, "ROLLBACK")
              error
          end
        rescue
          e ->
            _ = Exqlite.Sqlite3.execute(conn, "ROLLBACK")
            reraise e, __STACKTRACE__
        end
      end
    end

    @impl true
    def search_text(conn, query, opts) do
      scope = Keyword.get(opts, :scope, %{})
      limit = Keyword.get(opts, :limit, 10)

      # scope_params come first in the params list below, so placeholders start
      # at ?1 (offset 0), matching search_vector and list.
      {scope_sql, scope_params} = build_scope_clause(scope, 0)

      sql = """
      SELECT m.*, bm25(memories_fts) AS rank
      FROM memories_fts f
      JOIN memories m ON m.id = f.id
      WHERE memories_fts MATCH ?#{map_size(scope) + 1}
      #{scope_sql |> String.replace("WHERE", "AND")}
      ORDER BY rank
      LIMIT ?#{map_size(scope) + 2}
      """

      # Escape FTS5 special characters by wrapping each term in double quotes.
      # FTS5 inside-quotes escape rule: an embedded `"` is written as `""`.
      # Without this, a search term like `say "hi"` produced invalid FTS5
      # syntax and the call errored.
      escaped_query =
        query
        |> String.split(~r/\s+/, trim: true)
        |> Enum.map(fn term -> "\"" <> String.replace(term, "\"", "\"\"") <> "\"" end)
        |> Enum.join(" ")

      params = scope_params ++ [escaped_query, limit]

      case query_all(conn, sql, params) do
        {:ok, rows, columns} ->
          # bm25 returns negative values (closer to 0 = better match)
          # Normalize to 0..1 range where 1 is best
          entries_with_scores =
            rows
            |> Enum.map(fn row ->
              rank_idx = Enum.find_index(columns, &(&1 == "rank"))
              rank = Enum.at(row, rank_idx)
              entry = row_to_entry(columns, row)
              {entry, normalize_bm25(rank)}
            end)

          {:ok, entries_with_scores}

        error ->
          error
      end
    end

    @impl true
    def search_vector(conn, embedding, opts) when is_list(embedding) do
      scope = Keyword.get(opts, :scope, %{})
      limit = Keyword.get(opts, :limit, 10)
      min_score = Keyword.get(opts, :min_score, 0.0)

      if limit <= 0 do
        {:ok, []}
      else
        {scope_sql, scope_params} = build_scope_clause(scope, 0)

        sql = """
        SELECT id, embedding FROM memories
        WHERE embedding IS NOT NULL
        #{scope_sql |> String.replace("WHERE", "AND")}
        """

        query_bin = pack_floats(embedding)
        query_norm = l2_norm(embedding)
        packed_norm = packed_l2_norm(query_bin)

        query = {embedding, query_bin, query_norm, packed_norm}

        with {:ok, winners} <- scan_top_k(conn, sql, scope_params, query, min_score, limit) do
          hydrate_scored(conn, winners)
        end
      end
    end

    @impl true
    def list(conn, opts) do
      scope = Keyword.get(opts, :scope, %{})
      {scope_sql, scope_params} = build_scope_clause(scope, 0)

      sql =
        "SELECT * FROM memories #{scope_sql}" <>
          order_clause(Keyword.get(opts, :order)) <> limit_clause(Keyword.get(opts, :limit))

      case query_all(conn, sql, scope_params) do
        {:ok, rows, columns} ->
          {:ok, Enum.map(rows, &row_to_entry(columns, &1))}

        error ->
          error
      end
    end

    # `:order` / `:limit` are keyword atoms and integers from the caller, never
    # strings, so interpolating them cannot inject.
    defp order_clause(:newest), do: " ORDER BY created_at DESC"
    defp order_clause(_), do: ""

    defp limit_clause(limit) when is_integer(limit) and limit >= 0, do: " LIMIT #{limit}"
    defp limit_clause(_), do: ""

    # -- Private helpers --

    defp execute_bound(conn, sql, params) do
      with {:ok, stmt} <- Exqlite.Sqlite3.prepare(conn, sql) do
        try do
          :ok = Exqlite.Sqlite3.bind(stmt, params)

          case Exqlite.Sqlite3.step(conn, stmt) do
            :done -> :ok
            :busy -> {:error, :busy}
            {:error, _} = error -> error
          end
        after
          Exqlite.Sqlite3.release(conn, stmt)
        end
      end
    end

    defp query_all(conn, sql, params) do
      with {:ok, stmt} <- Exqlite.Sqlite3.prepare(conn, sql),
           :ok <- Exqlite.Sqlite3.bind(stmt, params) do
        {:ok, columns} = Exqlite.Sqlite3.columns(conn, stmt)
        result = fetch_rows(conn, stmt, [])
        Exqlite.Sqlite3.release(conn, stmt)

        case result do
          {:ok, rows} -> {:ok, rows, columns}
          {:error, _} = error -> error
        end
      end
    end

    defp fetch_rows(conn, stmt, acc) do
      case Exqlite.Sqlite3.step(conn, stmt) do
        {:row, row} -> fetch_rows(conn, stmt, [row | acc])
        :done -> {:ok, Enum.reverse(acc)}
        :busy -> {:error, :busy}
        {:error, _} = error -> error
      end
    end

    defp row_to_entry(columns, row) do
      map =
        columns
        |> Enum.zip(row)
        |> Map.new()

      %Entry{
        id: map["id"],
        content: map["content"],
        type: memory_type(map["type"]),
        importance: map["importance"] || 0.5,
        evergreen: int_to_bool(map["evergreen"]),
        embedding: decode_embedding(map["embedding"]),
        agent_id: map["agent_id"],
        session_id: map["session_id"],
        user_id: map["user_id"],
        namespace: map["namespace"],
        metadata: decode_json(map["metadata_json"]),
        access_count: map["access_count"] || 0,
        created_at: parse_datetime(map["created_at"]),
        updated_at: parse_datetime(map["updated_at"]),
        last_accessed_at: parse_datetime(map["last_accessed_at"])
      }
    end

    # Stored rows are not trusted input: decode the column through the literal
    # `Nous.Memory.Entry.memory_type/0` set, never `String.to_existing_atom/1`
    # (which accepts any atom the VM happens to hold). Unknown → the struct's
    # own default.
    defp memory_type("semantic"), do: :semantic
    defp memory_type("episodic"), do: :episodic
    defp memory_type("procedural"), do: :procedural
    defp memory_type(_other), do: :semantic

    defp build_scope_clause(scope, _param_offset) when map_size(scope) == 0, do: {"", []}

    defp build_scope_clause(scope, param_offset) do
      {clauses, params} =
        scope
        |> Enum.with_index(param_offset + 1)
        |> Enum.map(fn {{key, value}, idx} ->
          col = field_to_column(key)
          {"#{col} = ?#{idx}", value}
        end)
        |> Enum.unzip()

      sql = "WHERE " <> Enum.join(clauses, " AND ")
      {sql, params}
    end

    defp insert_fts(conn, id, content) do
      insert = "INSERT INTO memories_fts (id, content) VALUES (?1, ?2)"
      index = "INSERT OR REPLACE INTO memories_fts_rows VALUES (last_insert_rowid(), ?1)"

      with :ok <- execute_bound(conn, insert, [id, content]) do
        execute_bound(conn, index, [id])
      end
    end

    defp delete_fts(conn, id) do
      sql = """
      DELETE FROM memories_fts
      WHERE rowid IN (SELECT fts_rowid FROM memories_fts_rows WHERE id = ?1) AND id = ?1
      """

      with :ok <- execute_bound(conn, sql, [id]) do
        execute_bound(conn, "DELETE FROM memories_fts_rows WHERE id = ?1", [id])
      end
    end

    defp update_fts(conn, id, updated, updates)
         when is_map_key(updates, :content) or is_map_key(updates, :id) do
      with :ok <- delete_fts(conn, id), do: insert_fts(conn, updated.id, updated.content)
    end

    defp update_fts(_conn, _id, _updated, _updates), do: :ok

    # Allowlist of Entry field → physical column. Used to build `SET col = ?`
    # and `WHERE col = ?` fragments via string interpolation, so the column name
    # MUST NOT come from an arbitrary `to_string/1` of caller input — that would
    # be a SQL-identifier injection primitive. Keys are internal Entry field
    # atoms today, but an unknown field is a bug (or an attack), so fail loudly.
    @column_map %{
      id: "id",
      content: "content",
      type: "type",
      importance: "importance",
      evergreen: "evergreen",
      embedding: "embedding",
      agent_id: "agent_id",
      session_id: "session_id",
      user_id: "user_id",
      namespace: "namespace",
      metadata: "metadata_json",
      access_count: "access_count",
      created_at: "created_at",
      updated_at: "updated_at",
      last_accessed_at: "last_accessed_at"
    }

    defp field_to_column(field) do
      case Map.fetch(@column_map, field) do
        {:ok, col} ->
          col

        :error ->
          raise ArgumentError,
                "unknown memory column #{inspect(field)} — not in the allowlist " <>
                  "(#{@column_map |> Map.keys() |> Enum.sort() |> Enum.map_join(", ", &inspect/1)})"
      end
    end

    defp encode_field(:embedding, val), do: encode_embedding(val)
    defp encode_field(:metadata, val), do: JSON.encode!(val || %{})
    defp encode_field(:evergreen, val), do: bool_to_int(val)
    defp encode_field(:type, val), do: to_string(val)

    defp encode_field(key, val)
         when key in [:created_at, :updated_at, :last_accessed_at],
         do: datetime_to_iso(val)

    defp encode_field(_key, val), do: val

    defp encode_embedding(nil), do: nil

    defp encode_embedding(list) when is_list(list) do
      {:blob, @embedding_magic <> pack_floats(list)}
    end

    defp pack_floats(list) do
      for x <- list, into: <<>>, do: <<x::float-32-little>>
    end

    defp decode_embedding(nil), do: nil

    defp decode_embedding(<<0x00, "F32", rest::binary>>) when rem(byte_size(rest), 4) == 0 do
      decode_packed_floats(rest, [])
    end

    defp decode_embedding(<<0x00, "F32", _misaligned::binary>>), do: nil

    defp decode_embedding(blob) when is_binary(blob) do
      case JSON.decode(blob) do
        {:ok, decoded} when is_list(decoded) ->
          if Enum.all?(decoded, &is_number/1), do: decoded, else: nil

        {:ok, _other} ->
          nil

        {:error, reason} ->
          Logger.warning("Failed to decode embedding: #{inspect(reason)}")
          nil
      end
    end

    defp decode_packed_floats(<<x::float-32-little, rest::binary>>, acc),
      do: decode_packed_floats(rest, [x | acc])

    defp decode_packed_floats(<<>>, acc), do: Enum.reverse(acc)
    defp decode_packed_floats(_corrupt, _acc), do: nil

    defp decode_json(nil), do: %{}
    defp decode_json(str) when is_binary(str), do: decode_json_atoms(str)

    # Metadata is user-supplied (the `remember` tool's :metadata arg has a
    # wide-open object schema). Keys read from the DB that don't already
    # exist as atoms must NOT crash recall - leave them as binaries so a
    # single bad row can't break list/search.
    defp decode_json_atoms(str) when is_binary(str),
      do: str |> JSON.decode!() |> Nous.Util.atomize_keys()

    defp bool_to_int(true), do: 1
    defp bool_to_int(false), do: 0
    defp bool_to_int(nil), do: 0

    defp int_to_bool(1), do: true
    defp int_to_bool(0), do: false
    defp int_to_bool(nil), do: false

    defp datetime_to_iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
    defp datetime_to_iso(nil), do: DateTime.to_iso8601(DateTime.utc_now())

    defp parse_datetime(nil), do: nil

    defp parse_datetime(str) when is_binary(str) do
      case DateTime.from_iso8601(str) do
        {:ok, dt, _} -> dt
        _ -> nil
      end
    end

    defp normalize_bm25(rank) when is_number(rank) do
      # bm25() returns negative values; closer to 0 = better
      # Convert to 0..1 scale: score = 1 / (1 + abs(rank))
      1.0 / (1.0 + abs(rank))
    end

    defp normalize_bm25(_), do: 0.0

    defp scan_top_k(conn, sql, params, query, min_score, limit) do
      with {:ok, stmt} <- Exqlite.Sqlite3.prepare(conn, sql) do
        try do
          with :ok <- Exqlite.Sqlite3.bind(stmt, params) do
            step_top_k(conn, stmt, query, min_score, limit, :gb_sets.empty())
          end
        after
          Exqlite.Sqlite3.release(conn, stmt)
        end
      end
    end

    defp step_top_k(
           conn,
           stmt,
           {query_list, query_bin, query_norm, packed_norm} = query,
           min_score,
           limit,
           top_k
         ) do
      case Exqlite.Sqlite3.step(conn, stmt) do
        {:row, [id, blob]} ->
          score = score_embedding(query_list, query_bin, query_norm, packed_norm, blob)

          top_k =
            if score >= min_score do
              push_top_k(top_k, {score, id}, limit)
            else
              top_k
            end

          step_top_k(conn, stmt, query, min_score, limit, top_k)

        :done ->
          {:ok, top_k |> :gb_sets.to_list() |> Enum.reverse()}

        {:error, _} = error ->
          error
      end
    end

    defp push_top_k(top_k, item, limit) do
      if :gb_sets.size(top_k) < limit do
        :gb_sets.add(item, top_k)
      else
        lowest = :gb_sets.smallest(top_k)

        if item > lowest do
          {_dropped, rest} = :gb_sets.take_smallest(top_k)
          :gb_sets.add(item, rest)
        else
          top_k
        end
      end
    end

    defp hydrate_scored(_conn, []), do: {:ok, []}

    defp hydrate_scored(conn, winners) do
      ids = Enum.map(winners, fn {_score, id} -> id end)

      with {:ok, by_id} <- fetch_entries_by_ids(conn, ids) do
        results =
          for {score, id} <- winners,
              entry when not is_nil(entry) <- [Map.get(by_id, id)],
              do: {entry, score}

        {:ok, results}
      end
    end

    defp fetch_entries_by_ids(conn, ids) do
      ids
      |> Enum.chunk_every(@hydrate_batch_size)
      |> Enum.reduce_while({:ok, %{}}, fn chunk, {:ok, acc} ->
        placeholders = Enum.map_join(1..length(chunk), ", ", &"?#{&1}")
        sql = "SELECT * FROM memories WHERE id IN (#{placeholders})"

        case query_all(conn, sql, chunk) do
          {:ok, rows, columns} ->
            batch =
              Map.new(rows, fn row ->
                entry = row_to_entry(columns, row)
                {entry.id, entry}
              end)

            {:cont, {:ok, Map.merge(acc, batch)}}

          {:error, _} = error ->
            {:halt, error}
        end
      end)
    end

    defp score_embedding(
           _query_list,
           query_bin,
           _query_norm,
           packed_norm,
           <<0x00, "F32", cand::binary>>
         ) do
      cosine_packed(query_bin, cand, packed_norm)
    end

    defp score_embedding(query_list, _query_bin, query_norm, _packed_norm, blob) do
      cosine_similarity(query_list, query_norm, decode_embedding(blob) || [])
    end

    defp packed_l2_norm(bin), do: :math.sqrt(do_packed_sum_sq(bin, 0.0))

    defp do_packed_sum_sq(<<x::float-32-little, rest::binary>>, acc),
      do: do_packed_sum_sq(rest, acc + x * x)

    defp do_packed_sum_sq(<<>>, acc), do: acc
    defp do_packed_sum_sq(_corrupt, _acc), do: 0.0

    defp cosine_packed(a, b, _query_norm)
         when byte_size(a) != byte_size(b) or byte_size(a) == 0,
         do: 0.0

    defp cosine_packed(_a, _b, query_norm) when query_norm == 0.0, do: 0.0

    defp cosine_packed(a, b, query_norm) do
      do_cosine_packed(a, b, 0.0, 0.0, query_norm)
    end

    defp do_cosine_packed(
           <<x::float-32-little, ra::binary>>,
           <<y::float-32-little, rb::binary>>,
           dot,
           sum_b2,
           query_norm
         ) do
      do_cosine_packed(ra, rb, dot + x * y, sum_b2 + y * y, query_norm)
    end

    defp do_cosine_packed(<<>>, <<>>, dot, sum_b2, query_norm) do
      if sum_b2 == 0.0, do: 0.0, else: dot / (query_norm * :math.sqrt(sum_b2))
    end

    defp do_cosine_packed(_a, _b, _dot, _sum_b2, _query_norm), do: 0.0
    defp l2_norm(v), do: :math.sqrt(Enum.reduce(v, 0.0, fn x, acc -> acc + x * x end))

    defp cosine_similarity(_a, _query_norm, []), do: 0.0
    defp cosine_similarity(a, _query_norm, b) when length(a) != length(b), do: 0.0

    defp cosine_similarity(a, query_norm, b) do
      dot = Enum.zip(a, b) |> Enum.reduce(0.0, fn {x, y}, acc -> acc + x * y end)
      mag_b = l2_norm(b)

      if query_norm == 0.0 or mag_b == 0.0, do: 0.0, else: dot / (query_norm * mag_b)
    end
  end
else
  defmodule Nous.Memory.Store.SQLite do
    @moduledoc """
    SQLite-backed memory store (stub).

    Add `{:exqlite, "~> 0.43"}` to your dependencies to enable this store.
    """

    @behaviour Nous.Memory.Store

    @dialyzer {:nowarn_function,
               init: 1,
               store: 2,
               fetch: 2,
               delete: 2,
               update: 3,
               search_text: 3,
               search_vector: 3,
               list: 2}

    @error {:error, "Exqlite is not available. Add {:exqlite, \"~> 0.43\"} to your dependencies."}

    @impl true
    def init(_opts), do: @error

    @impl true
    def store(_state, _entry), do: @error

    @impl true
    def fetch(_state, _id), do: @error

    @impl true
    def delete(_state, _id), do: @error

    @impl true
    def update(_state, _id, _updates), do: @error

    @impl true
    def search_text(_state, _query, _opts), do: @error

    @impl true
    def search_vector(_state, _embedding, _opts), do: @error

    @impl true
    def list(_state, _opts), do: @error
  end
end
