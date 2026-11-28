defmodule Nous.MCP.InputSchema do
  @moduledoc false

  # Explicitly recognize each assertion we enforce. In particular, never
  # fetch a remote $ref or ignore an unfamiliar constraint on a remote write.
  @types ~w(object array string number integer boolean null)
  @size_keys ~w(minProperties maxProperties minItems maxItems minLength maxLength)
  @number_keys ~w(minimum maximum exclusiveMinimum exclusiveMaximum)
  @combinations ~w(allOf anyOf oneOf)

  def supported?(value) when is_boolean(value), do: true
  def supported?(schema) when is_map(schema), do: Enum.all?(schema, &supported_keyword?/1)
  def supported?(_), do: false

  defp supported_keyword?({"type", type}) when is_binary(type), do: type in @types

  defp supported_keyword?({"type", types}) when is_list(types),
    do: types != [] and Enum.all?(types, &(&1 in @types)) and Enum.uniq(types) == types

  defp supported_keyword?({"properties", properties}) when is_map(properties),
    do: Enum.all?(properties, fn {_, sub} -> supported?(sub) end)

  defp supported_keyword?({key, sub}) when key in ["additionalProperties", "items", "not"],
    do: supported?(sub)

  defp supported_keyword?({"required", names}) when is_list(names),
    do: Enum.all?(names, &is_binary/1) and names == Enum.uniq(names)

  defp supported_keyword?({"enum", values}), do: is_list(values) and values != []

  defp supported_keyword?({key, schemas}) when key in @combinations and is_list(schemas),
    do: schemas != [] and Enum.all?(schemas, &supported?/1)

  defp supported_keyword?({key, n}) when key in @size_keys, do: is_integer(n) and n >= 0
  defp supported_keyword?({key, n}) when key in @number_keys, do: is_number(n)
  defp supported_keyword?({"uniqueItems", value}), do: is_boolean(value)
  defp supported_keyword?({key, _}) when key in ["default", "const"], do: true
  defp supported_keyword?({"examples", examples}), do: is_list(examples)

  defp supported_keyword?({key, text}) when key in ["title", "description", "$comment"],
    do: is_binary(text)

  defp supported_keyword?({key, flag}) when key in ["readOnly", "writeOnly", "deprecated"],
    do: is_boolean(flag)

  defp supported_keyword?({"$schema", dialect}),
    do:
      dialect in [
        "https://json-schema.org/draft/2020-12/schema",
        "https://json-schema.org/draft/2020-12/schema#"
      ]

  defp supported_keyword?(_), do: false

  def matches?(true, _), do: true
  def matches?(false, _), do: false

  def matches?(schema, value) do
    Enum.all?(schema, fn keyword -> matches_keyword?(keyword, value, schema) end)
  end

  defp matches_keyword?({"type", types}, value, _),
    do: Enum.any?(List.wrap(types), &matches_type?(&1, value))

  defp matches_keyword?({"const", const}, value, _), do: value == const
  defp matches_keyword?({"enum", choices}, value, _), do: Enum.any?(choices, &(&1 == value))
  defp matches_keyword?({"not", sub}, value, _), do: not matches?(sub, value)
  defp matches_keyword?({"allOf", subs}, value, _), do: Enum.all?(subs, &matches?(&1, value))
  defp matches_keyword?({"anyOf", subs}, value, _), do: Enum.any?(subs, &matches?(&1, value))

  defp matches_keyword?({"oneOf", subs}, value, _),
    do: Enum.count(subs, &matches?(&1, value)) == 1

  defp matches_keyword?({"properties", properties}, value, _) when is_map(value) do
    Enum.all?(properties, fn {key, sub} ->
      not Map.has_key?(value, key) or matches?(sub, value[key])
    end)
  end

  defp matches_keyword?({"additionalProperties", sub}, value, schema) when is_map(value) do
    properties = Map.get(schema, "properties", %{})
    Enum.all?(value, fn {key, v} -> Map.has_key?(properties, key) or matches?(sub, v) end)
  end

  defp matches_keyword?({"required", names}, value, _) when is_map(value),
    do: Enum.all?(names, &Map.has_key?(value, &1))

  defp matches_keyword?({"items", sub}, value, _) when is_list(value),
    do: Enum.all?(value, &matches?(sub, &1))

  defp matches_keyword?({"uniqueItems", true}, value, _) when is_list(value) do
    # JSON number equality treats 1 and 1.0 as equal, including in objects.
    value |> Enum.sort() |> distinct?()
  end

  defp matches_keyword?({"minItems", n}, v, _) when is_list(v), do: length(v) >= n
  defp matches_keyword?({"maxItems", n}, v, _) when is_list(v), do: length(v) <= n
  defp matches_keyword?({"minProperties", n}, v, _) when is_map(v), do: map_size(v) >= n
  defp matches_keyword?({"maxProperties", n}, v, _) when is_map(v), do: map_size(v) <= n
  defp matches_keyword?({"minimum", n}, v, _) when is_number(v), do: v >= n
  defp matches_keyword?({"maximum", n}, v, _) when is_number(v), do: v <= n
  defp matches_keyword?({"exclusiveMinimum", n}, v, _) when is_number(v), do: v > n
  defp matches_keyword?({"exclusiveMaximum", n}, v, _) when is_number(v), do: v < n
  defp matches_keyword?({"minLength", n}, v, _) when is_binary(v), do: codepoint_count(v) >= n
  defp matches_keyword?({"maxLength", n}, v, _) when is_binary(v), do: codepoint_count(v) <= n

  # Annotations and assertions applying to a different instance type.
  defp matches_keyword?(_, _, _), do: true

  defp codepoint_count(v), do: length(:unicode.characters_to_list(v))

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
