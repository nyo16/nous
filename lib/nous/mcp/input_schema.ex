defmodule Nous.MCP.InputSchema do
  @moduledoc false

  # Explicitly recognize each assertion we enforce. In particular, never
  # fetch a remote $ref or ignore an unfamiliar constraint on a remote write.
  @types ~w(object array string number integer boolean null)
  @size_keys ~w(minProperties maxProperties minItems maxItems minLength maxLength)
  @number_keys ~w(minimum maximum exclusiveMinimum exclusiveMaximum)
  @combinations ~w(allOf anyOf oneOf)
  @max_schema_depth 16
  @max_schema_nodes 500
  @max_schema_bytes 65_536

  def supported?(schema) do
    with :ok <- check_external_size(schema),
         {:ok, _remaining} <- check_supported(schema, 0, @max_schema_nodes),
         :ok <- check_json_size(schema) do
      true
    else
      _ -> false
    end
  end

  defp check_external_size(schema) do
    if :erlang.external_size(schema) <= @max_schema_bytes * 4, do: :ok, else: :error
  end

  defp check_json_size(schema) do
    if IO.iodata_length(JSON.encode_to_iodata!(schema)) <= @max_schema_bytes,
      do: :ok,
      else: :error
  rescue
    _ -> :error
  end

  defp check_supported(_schema, depth, remaining)
       when depth > @max_schema_depth or remaining <= 0,
       do: :error

  defp check_supported(value, _depth, remaining) when is_boolean(value),
    do: {:ok, remaining - 1}

  defp check_supported(schema, depth, remaining) when is_map(schema) do
    Enum.reduce_while(schema, {:ok, remaining - 1}, fn keyword, {:ok, rem} ->
      case supported_keyword?(keyword, depth, rem) do
        {:ok, next_rem} -> {:cont, {:ok, next_rem}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp check_supported(_, _, _), do: :error

  defp supported_keyword?({"type", type}, _depth, rem) when is_binary(type) do
    if type in @types, do: {:ok, rem}, else: :error
  end

  defp supported_keyword?({"type", types}, _depth, rem) when is_list(types) do
    if types != [] and Enum.all?(types, &(&1 in @types)) and Enum.uniq(types) == types,
      do: {:ok, rem},
      else: :error
  end

  defp supported_keyword?({"properties", properties}, depth, rem) when is_map(properties) do
    Enum.reduce_while(properties, {:ok, rem}, fn {_k, sub}, {:ok, r} ->
      case check_supported(sub, depth + 1, r) do
        {:ok, next_r} -> {:cont, {:ok, next_r}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp supported_keyword?({key, sub}, depth, rem)
       when key in ["additionalProperties", "items", "not"] do
    check_supported(sub, depth + 1, rem)
  end

  defp supported_keyword?({"required", names}, _depth, rem) when is_list(names) do
    if Enum.all?(names, &is_binary/1) and names == Enum.uniq(names),
      do: {:ok, rem},
      else: :error
  end

  defp supported_keyword?({"enum", values}, _depth, rem) do
    if is_list(values) and values != [], do: {:ok, rem}, else: :error
  end

  defp supported_keyword?({key, schemas}, depth, rem)
       when key in @combinations and is_list(schemas) and schemas != [] do
    Enum.reduce_while(schemas, {:ok, rem}, fn sub, {:ok, r} ->
      case check_supported(sub, depth + 1, r) do
        {:ok, next_r} -> {:cont, {:ok, next_r}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp supported_keyword?({key, n}, _depth, rem) when key in @size_keys do
    if is_integer(n) and n >= 0, do: {:ok, rem}, else: :error
  end

  defp supported_keyword?({key, n}, _depth, rem) when key in @number_keys do
    if is_number(n), do: {:ok, rem}, else: :error
  end

  defp supported_keyword?({"uniqueItems", value}, _depth, rem) do
    if is_boolean(value), do: {:ok, rem}, else: :error
  end

  defp supported_keyword?({key, _}, _depth, rem) when key in ["default", "const"],
    do: {:ok, rem}

  defp supported_keyword?({"examples", examples}, _depth, rem) do
    if is_list(examples), do: {:ok, rem}, else: :error
  end

  defp supported_keyword?({key, text}, _depth, rem)
       when key in ["title", "description", "$comment"] do
    if is_binary(text), do: {:ok, rem}, else: :error
  end

  defp supported_keyword?({key, flag}, _depth, rem)
       when key in ["readOnly", "writeOnly", "deprecated"] do
    if is_boolean(flag), do: {:ok, rem}, else: :error
  end

  defp supported_keyword?({"$schema", dialect}, _depth, rem) do
    if dialect in [
         "https://json-schema.org/draft/2020-12/schema",
         "https://json-schema.org/draft/2020-12/schema#"
       ] do
      {:ok, rem}
    else
      :error
    end
  end

  defp supported_keyword?(_, _depth, _rem), do: :error

  def matches?(schema, value) do
    case check_matches(schema, value, 0, @max_schema_nodes) do
      {:ok, true, _remaining} -> true
      _ -> false
    end
  end

  defp check_matches(_schema, _value, depth, remaining)
       when depth > @max_schema_depth or remaining <= 0,
       do: :budget_exceeded

  defp check_matches(true, _value, _depth, remaining), do: {:ok, true, remaining - 1}
  defp check_matches(false, _value, _depth, remaining), do: {:ok, false, remaining - 1}

  defp check_matches(schema, value, depth, remaining) when is_map(schema) do
    Enum.reduce_while(schema, {:ok, true, remaining - 1}, fn keyword, {:ok, true, rem} ->
      case matches_keyword?(keyword, value, schema, depth, rem) do
        {:ok, true, next_rem} -> {:cont, {:ok, true, next_rem}}
        {:ok, false, next_rem} -> {:halt, {:ok, false, next_rem}}
        :budget_exceeded -> {:halt, :budget_exceeded}
      end
    end)
  end

  defp check_matches(_schema, _value, _depth, _remaining), do: {:ok, false, 0}

  defp matches_keyword?({"type", types}, value, _schema, _depth, rem),
    do: {:ok, Enum.any?(List.wrap(types), &matches_type?(&1, value)), rem}

  defp matches_keyword?({"const", const}, value, _schema, _depth, rem),
    do: {:ok, value == const, rem}

  defp matches_keyword?({"enum", choices}, value, _schema, _depth, rem),
    do: {:ok, Enum.any?(choices, &(&1 == value)), rem}

  defp matches_keyword?({"not", sub}, value, _schema, depth, rem) do
    case check_matches(sub, value, depth + 1, rem) do
      {:ok, matched?, next_rem} -> {:ok, not matched?, next_rem}
      :budget_exceeded -> :budget_exceeded
    end
  end

  defp matches_keyword?({"allOf", subs}, value, _schema, depth, rem) do
    Enum.reduce_while(subs, {:ok, true, rem}, fn sub, {:ok, true, r} ->
      case check_matches(sub, value, depth + 1, r) do
        {:ok, true, next_r} -> {:cont, {:ok, true, next_r}}
        {:ok, false, next_r} -> {:halt, {:ok, false, next_r}}
        :budget_exceeded -> {:halt, :budget_exceeded}
      end
    end)
  end

  defp matches_keyword?({"anyOf", subs}, value, _schema, depth, rem) do
    Enum.reduce_while(subs, {:ok, false, rem}, fn sub, {:ok, false, r} ->
      case check_matches(sub, value, depth + 1, r) do
        {:ok, true, next_r} -> {:halt, {:ok, true, next_r}}
        {:ok, false, next_r} -> {:cont, {:ok, false, next_r}}
        :budget_exceeded -> {:halt, :budget_exceeded}
      end
    end)
  end

  defp matches_keyword?({"oneOf", subs}, value, _schema, depth, rem) do
    subs
    |> Enum.reduce_while({:ok, 0, rem}, fn sub, {:ok, count, r} ->
      case check_matches(sub, value, depth + 1, r) do
        {:ok, true, next_r} ->
          if count + 1 > 1,
            do: {:halt, {:ok, count + 1, next_r}},
            else: {:cont, {:ok, count + 1, next_r}}

        {:ok, false, next_r} ->
          {:cont, {:ok, count, next_r}}

        :budget_exceeded ->
          {:halt, :budget_exceeded}
      end
    end)
    |> case do
      {:ok, 1, next_r} -> {:ok, true, next_r}
      {:ok, _count, next_r} -> {:ok, false, next_r}
      :budget_exceeded -> :budget_exceeded
    end
  end

  defp matches_keyword?({"properties", properties}, value, _schema, depth, rem)
       when is_map(value) do
    Enum.reduce_while(properties, {:ok, true, rem}, fn {key, sub}, {:ok, true, r} ->
      if Map.has_key?(value, key) do
        case check_matches(sub, value[key], depth + 1, r) do
          {:ok, true, next_r} -> {:cont, {:ok, true, next_r}}
          {:ok, false, next_r} -> {:halt, {:ok, false, next_r}}
          :budget_exceeded -> {:halt, :budget_exceeded}
        end
      else
        {:cont, {:ok, true, r}}
      end
    end)
  end

  defp matches_keyword?({"additionalProperties", sub}, value, schema, depth, rem)
       when is_map(value) do
    properties = Map.get(schema, "properties", %{})

    Enum.reduce_while(value, {:ok, true, rem}, fn {key, v}, {:ok, true, r} ->
      if Map.has_key?(properties, key) do
        {:cont, {:ok, true, r}}
      else
        case check_matches(sub, v, depth + 1, r) do
          {:ok, true, next_r} -> {:cont, {:ok, true, next_r}}
          {:ok, false, next_r} -> {:halt, {:ok, false, next_r}}
          :budget_exceeded -> {:halt, :budget_exceeded}
        end
      end
    end)
  end

  defp matches_keyword?({"required", names}, value, _schema, _depth, rem) when is_map(value),
    do: {:ok, Enum.all?(names, &Map.has_key?(value, &1)), rem}

  defp matches_keyword?({"items", sub}, value, _schema, depth, rem) when is_list(value) do
    Enum.reduce_while(value, {:ok, true, rem}, fn item, {:ok, true, r} ->
      case check_matches(sub, item, depth + 1, r) do
        {:ok, true, next_r} -> {:cont, {:ok, true, next_r}}
        {:ok, false, next_r} -> {:halt, {:ok, false, next_r}}
        :budget_exceeded -> {:halt, :budget_exceeded}
      end
    end)
  end

  defp matches_keyword?({"uniqueItems", true}, value, _schema, _depth, rem) when is_list(value) do
    # JSON number equality treats 1 and 1.0 as equal, including in objects.
    {:ok, value |> Enum.sort() |> distinct?(), rem}
  end

  defp matches_keyword?({"minItems", n}, v, _schema, _depth, rem) when is_list(v),
    do: {:ok, length(v) >= n, rem}

  defp matches_keyword?({"maxItems", n}, v, _schema, _depth, rem) when is_list(v),
    do: {:ok, length(v) <= n, rem}

  defp matches_keyword?({"minProperties", n}, v, _schema, _depth, rem) when is_map(v),
    do: {:ok, map_size(v) >= n, rem}

  defp matches_keyword?({"maxProperties", n}, v, _schema, _depth, rem) when is_map(v),
    do: {:ok, map_size(v) <= n, rem}

  defp matches_keyword?({"minimum", n}, v, _schema, _depth, rem) when is_number(v),
    do: {:ok, v >= n, rem}

  defp matches_keyword?({"maximum", n}, v, _schema, _depth, rem) when is_number(v),
    do: {:ok, v <= n, rem}

  defp matches_keyword?({"exclusiveMinimum", n}, v, _schema, _depth, rem) when is_number(v),
    do: {:ok, v > n, rem}

  defp matches_keyword?({"exclusiveMaximum", n}, v, _schema, _depth, rem) when is_number(v),
    do: {:ok, v < n, rem}

  defp matches_keyword?({"minLength", n}, v, _schema, _depth, rem) when is_binary(v) do
    case codepoint_count(v, 0) do
      {:ok, count} -> {:ok, count >= n, rem}
      :error -> {:ok, false, rem}
    end
  end

  defp matches_keyword?({"maxLength", n}, v, _schema, _depth, rem) when is_binary(v) do
    case codepoint_count(v, 0) do
      {:ok, count} -> {:ok, count <= n, rem}
      :error -> {:ok, false, rem}
    end
  end

  # Annotations and assertions applying to a different instance type.
  defp matches_keyword?(_, _, _, _, rem), do: {:ok, true, rem}

  defp codepoint_count(<<_::utf8, rest::binary>>, count),
    do: codepoint_count(rest, count + 1)

  defp codepoint_count(<<>>, count), do: {:ok, count}
  defp codepoint_count(_, _count), do: :error

  defp distinct?([a, b | _]) when a == b, do: false
  defp distinct?([_ | tail]), do: distinct?(tail)
  defp distinct?([]), do: true

  defp matches_type?("object", value), do: is_map(value)
  defp matches_type?("array", value), do: is_list(value)
  defp matches_type?("string", value), do: is_binary(value)
  defp matches_type?("number", value), do: is_number(value)
  defp matches_type?("integer", value), do: is_number(value) and trunc(value) == value
  defp matches_type?("boolean", value), do: is_boolean(value)
  defp matches_type?("null", value), do: is_nil(value)
end
