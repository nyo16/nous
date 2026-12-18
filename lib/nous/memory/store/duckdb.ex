if Code.ensure_loaded?(Duckdbex) do
  defmodule Nous.Memory.Store.DuckDB do
    @moduledoc """
    DuckDB-backed memory store using Duckdbex.

    Uses native DuckDB array columns for embeddings and `list_cosine_similarity`
    for vector search. Text search uses ILIKE as a fallback.

    ## Options

      * `:path` - database file path (default: `":memory:"`)
    """

    @behaviour Nous.Memory.Store

    alias Nous.Memory.Entry

    @create_memories """
    CREATE TABLE IF NOT EXISTS memories (
      id VARCHAR PRIMARY KEY,
      content VARCHAR NOT NULL,
      type VARCHAR NOT NULL DEFAULT 'semantic',
      importance DOUBLE NOT NULL DEFAULT 0.5,
      evergreen BOOLEAN NOT NULL DEFAULT false,
      embedding DOUBLE[],
      agent_id VARCHAR,
      session_id VARCHAR,
      user_id VARCHAR,
      namespace VARCHAR,
      metadata_json VARCHAR DEFAULT '{}',
      access_count INTEGER NOT NULL DEFAULT 0,
      created_at VARCHAR NOT NULL,
      updated_at VARCHAR NOT NULL,
      last_accessed_at VARCHAR NOT NULL
    )
    """

    @impl true
    def init(opts) do
      path = Keyword.get(opts, :path, ":memory:")

      with {:ok, db} <- Nous.StoreFile.open(path, &Duckdbex.open/1, &Duckdbex.release/1),
           {:ok, conn} <- Duckdbex.connection(db),
           {:ok, _} <- Duckdbex.query(conn, @create_memories) do
        # Try to load FTS extension but don't fail if unavailable
        _ = Duckdbex.query(conn, "INSTALL fts")
        _ = Duckdbex.query(conn, "LOAD fts")

        {:ok, %{db: db, conn: conn}}
      end
    end

    @impl true
    def store(%{conn: conn} = state, %Entry{} = entry) do
      sql = """
      INSERT INTO memories (id, content, type, importance, evergreen, embedding,
        agent_id, session_id, user_id, namespace, metadata_json, access_count,
        created_at, updated_at, last_accessed_at)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15)
      """

      params = [
        entry.id,
        entry.content,
        to_string(entry.type),
        entry.importance,
        entry.evergreen,
        entry.embedding,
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

      case Duckdbex.query(conn, sql, params) do
        {:ok, _} -> {:ok, state}
        {:error, reason} -> {:error, reason}
      end
    end

    @impl true
    def fetch(%{conn: conn}, id) do
      sql = "SELECT * FROM memories WHERE id = $1"

      with {:ok, result} <- Duckdbex.query(conn, sql, [id]) do
        case Duckdbex.fetch_all(result) do
          [row] ->
            columns = Duckdbex.columns(result)
            {:ok, row_to_entry(columns, row)}

          [] ->
            {:error, :not_found}
        end
      end
    end

    @impl true
    def delete(%{conn: conn} = state, id) do
      sql = "DELETE FROM memories WHERE id = $1"

      case Duckdbex.query(conn, sql, [id]) do
        {:ok, _} -> {:ok, state}
        {:error, reason} -> {:error, reason}
      end
    end

    @impl true
    def update(%{conn: conn} = state, id, updates) when is_map(updates) do
      case fetch(state, id) do
        {:ok, entry} ->
          now = DateTime.utc_now()
          updates = Map.put(updates, :updated_at, now)
          updated = struct(entry, updates)

          {set_clauses, params} =
            updates
            |> Enum.with_index(1)
            |> Enum.map(fn {{key, _val}, idx} ->
              col = field_to_column(key)
              value = encode_field(key, Map.get(updated, key))
              {"#{col} = $#{idx}", value}
            end)
            |> Enum.unzip()

          sql =
            "UPDATE memories SET #{Enum.join(set_clauses, ", ")} WHERE id = $#{length(params) + 1}"

          params = params ++ [id]

          case Duckdbex.query(conn, sql, params) do
            {:ok, _} -> {:ok, state}
            {:error, reason} -> {:error, reason}
          end

        error ->
          error
      end
    end

    @impl true
    def search_text(%{conn: conn} = _state, query, opts) do
      scope = Keyword.get(opts, :scope, %{})
      limit = Keyword.get(opts, :limit, 10)
      min_score = Keyword.get(opts, :min_score, 0.0)

      {scope_sql, scope_params, next_idx} = build_scope_clause(scope, 1)

      # One bound `%term%` pattern PER TERM (LIKE wildcards in the term
      # escaped), OR-ed so a row matching any term is a candidate; relevance is
      # then scored in Elixir. Bound patterns rather than `'%' || $n || '%'`:
      # DuckDB cannot infer a parameter's type inside the concatenation and
      # rejects the statement as unbound.
      terms = String.split(query, ~r/\s+/, trim: true)

      if terms == [] do
        {:ok, []}
      else
        {term_clauses, term_params} =
          terms
          |> Enum.with_index(next_idx)
          |> Enum.map(fn {term, idx} ->
            {"content ILIKE $#{idx} ESCAPE '\\'", like_pattern(term)}
          end)
          |> Enum.unzip()

        limit_idx = next_idx + length(terms)
        scope_and = if scope_sql == "", do: "", else: " AND " <> scope_sql

        sql = """
        SELECT * FROM memories
        WHERE (#{Enum.join(term_clauses, " OR ")})#{scope_and}
        LIMIT $#{limit_idx}
        """

        params = scope_params ++ term_params ++ [limit]

        case Duckdbex.query(conn, sql, params) do
          {:ok, result} ->
            columns = Duckdbex.columns(result)
            rows = Duckdbex.fetch_all(result)

            entries_with_scores =
              rows
              |> Enum.map(fn row ->
                entry = row_to_entry(columns, row)
                {entry, text_relevance_score(entry.content, query)}
              end)
              |> Enum.filter(fn {_entry, score} -> score > min_score end)
              |> Enum.sort_by(fn {_entry, score} -> score end, :desc)

            {:ok, entries_with_scores}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end

    defp like_pattern(term) do
      escaped = String.replace(term, ["\\", "%", "_"], fn c -> "\\" <> c end)
      "%" <> escaped <> "%"
    end

    @impl true
    def search_vector(%{conn: conn} = _state, embedding, opts) when is_list(embedding) do
      scope = Keyword.get(opts, :scope, %{})
      limit = Keyword.get(opts, :limit, 10)
      min_score = Keyword.get(opts, :min_score, 0.0)

      {scope_sql, scope_params, next_idx} = build_scope_clause(scope, 1)

      embedding_clause = "WHERE embedding IS NOT NULL"
      scope_and = if scope_sql == "", do: "", else: " AND " <> scope_sql

      sql = """
      SELECT *, list_cosine_similarity(embedding, $#{next_idx}::DOUBLE[]) AS score
      FROM memories
      #{embedding_clause}#{scope_and}
      ORDER BY score DESC
      LIMIT $#{next_idx + 1}
      """

      params = scope_params ++ [embedding, limit]

      case Duckdbex.query(conn, sql, params) do
        {:ok, result} ->
          columns = Duckdbex.columns(result)
          rows = Duckdbex.fetch_all(result)

          entries_with_scores =
            rows
            |> Enum.map(fn row ->
              score_idx = Enum.find_index(columns, &(&1 == "score"))
              score = Enum.at(row, score_idx) || 0.0
              entry = row_to_entry(columns, row)
              {entry, score}
            end)
            |> Enum.filter(fn {_entry, score} -> score >= min_score end)

          {:ok, entries_with_scores}

        {:error, reason} ->
          {:error, reason}
      end
    end

    @impl true
    def list(%{conn: conn} = _state, opts) do
      scope = Keyword.get(opts, :scope, %{})
      {scope_sql, scope_params, _next_idx} = build_scope_clause(scope, 1)

      where = if scope_sql == "", do: "", else: "WHERE " <> scope_sql

      sql =
        "SELECT * FROM memories #{where}" <>
          order_clause(Keyword.get(opts, :order)) <> limit_clause(Keyword.get(opts, :limit))

      case Duckdbex.query(conn, sql, scope_params) do
        {:ok, result} ->
          columns = Duckdbex.columns(result)
          rows = Duckdbex.fetch_all(result)
          {:ok, Enum.map(rows, &row_to_entry(columns, &1))}

        {:error, reason} ->
          {:error, reason}
      end
    end

    # `:order` / `:limit` are keyword atoms and integers from the caller, never
    # strings, so interpolating them cannot inject.
    defp order_clause(:newest), do: " ORDER BY created_at DESC"
    defp order_clause(_), do: ""

    defp limit_clause(limit) when is_integer(limit) and limit >= 0, do: " LIMIT #{limit}"
    defp limit_clause(_), do: ""

    # -- Private helpers --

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
        evergreen: to_bool(map["evergreen"]),
        embedding: map["embedding"],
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

    defp build_scope_clause(scope, start_idx) when map_size(scope) == 0,
      do: {"", [], start_idx}

    defp build_scope_clause(scope, start_idx) do
      {clauses, params, next_idx} =
        scope
        |> Enum.reduce({[], [], start_idx}, fn {key, value}, {cls, pms, idx} ->
          col = field_to_column(key)
          {cls ++ ["#{col} = $#{idx}"], pms ++ [value], idx + 1}
        end)

      {Enum.join(clauses, " AND "), params, next_idx}
    end

    # Allowlist of Entry field → physical column. Column names are interpolated
    # into `SET col = $n` / `WHERE col = $n`, so they must never be a raw
    # `to_string/1` of caller input (SQL-identifier injection primitive). Keys
    # are internal Entry field atoms; an unknown field is a bug/attack → fail.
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

    defp encode_field(:embedding, val), do: val
    defp encode_field(:metadata, val), do: JSON.encode!(val || %{})
    defp encode_field(:evergreen, val), do: val
    defp encode_field(:type, val), do: to_string(val)

    defp encode_field(key, val)
         when key in [:created_at, :updated_at, :last_accessed_at],
         do: datetime_to_iso(val)

    defp encode_field(_key, val), do: val

    defp decode_json(nil), do: %{}
    defp decode_json(str) when is_binary(str), do: decode_json_atoms(str)

    # Metadata is user-supplied; never crash on unknown keys.
    defp decode_json_atoms(str) when is_binary(str),
      do: str |> JSON.decode!() |> Nous.Util.atomize_keys()

    defp to_bool(true), do: true
    defp to_bool(false), do: false
    defp to_bool(1), do: true
    defp to_bool(0), do: false
    defp to_bool(nil), do: false

    defp datetime_to_iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
    defp datetime_to_iso(nil), do: DateTime.to_iso8601(DateTime.utc_now())

    defp parse_datetime(nil), do: nil

    defp parse_datetime(str) when is_binary(str) do
      case DateTime.from_iso8601(str) do
        {:ok, dt, _} -> dt
        _ -> nil
      end
    end

    # Fraction of query terms present in the content (case-insensitive). This
    # matches the candidate SQL above, which selects a row when ANY term
    # matches: a row must never be a candidate and then score 0 — the old
    # whole-phrase `String.split(content, query)` did exactly that for any
    # multi-word query, so every such search returned nothing.
    defp text_relevance_score(content, query) do
      content_lower = String.downcase(content)
      terms = query |> String.downcase() |> String.split(~r/\s+/, trim: true)

      case terms do
        [] -> 0.0
        _ -> Enum.count(terms, &String.contains?(content_lower, &1)) / length(terms)
      end
    end
  end
else
  defmodule Nous.Memory.Store.DuckDB do
    @moduledoc """
    DuckDB-backed memory store (stub).

    Add `{:duckdbex, "~> 0.7"}` to your dependencies to enable this store.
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

    @error {:error,
            "Duckdbex is not available. Add {:duckdbex, \"~> 0.7\"} to your dependencies."}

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
