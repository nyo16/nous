defmodule Nous.ToolSchema do
  @moduledoc """
  Convert tools to different schema formats for various providers.

  Different LLM providers expect different tool schema formats:

  - **OpenAI format**: String keys, function wrapper
  - **Anthropic format**: Atom keys, input_schema field
  - **Custom providers**: May require format-specific adaptations

  ## Examples

      # Convert to OpenAI format (used by OpenAI, Groq, OpenRouter, local providers)
      openai_schema = ToolSchema.to_openai(tool)
      # Returns: %{"type" => "function", "function" => %{"name" => "...", ...}}

      # Convert to Anthropic format (used by Claude)
      anthropic_schema = ToolSchema.to_anthropic(tool)
      # Returns: %{name: "...", description: "...", input_schema: %{type: :object, ...}}

  The schema conversion preserves all tool metadata while adapting to provider requirements.
  """

  alias Nous.Tool

  @doc """
  Convert tool to OpenAI function calling schema (string keys).

  Deprecated alias — call `Nous.Tool.to_openai_schema/1` directly. This
  module's `to_anthropic/1` and `to_gemini/1` are the actively used
  conversions; `to_openai/1` is only kept for backward compatibility.
  """
  @deprecated "Use Nous.Tool.to_openai_schema/1 directly"
  @spec to_openai(Tool.t()) :: map()
  def to_openai(tool) do
    Tool.to_openai_schema(tool)
  end

  @doc """
  Convert tool to Gemini/Vertex `functionDeclarations` schema (string keys).

  Vertex/Gemini's function declaration is shaped like OpenAI's inner `function`
  object, minus the `strict` field which is OpenAI-specific.

  Returns:

      %{
        "name" => "...",
        "description" => "...",
        "parameters" => %{...}
      }
  """
  @spec to_gemini(Tool.t()) :: map()
  def to_gemini(tool) do
    %{"function" => function} = Tool.to_openai_schema(tool)

    function
    |> Map.delete("strict")
    |> Map.update("parameters", %{}, &strip_unsupported_schema_keys/1)
  end

  # Vertex's parameters schema rejects fields like `additionalProperties` /
  # `$schema`. Drop the well-known unsupported ones so callers don't have to
  # think about it.
  defp strip_unsupported_schema_keys(schema) when is_map(schema) do
    schema
    |> Map.drop(["additionalProperties", "$schema"])
    |> Map.new(fn {k, v} -> {k, strip_unsupported_schema_keys(v)} end)
  end

  defp strip_unsupported_schema_keys(list) when is_list(list),
    do: Enum.map(list, &strip_unsupported_schema_keys/1)

  defp strip_unsupported_schema_keys(value), do: value

  @doc """
  Convert tool to Anthropic tool schema (atom keys).

  Anthropic uses a different format with atom keys:
  %{
    name: "tool_name",
    description: "Tool description",
    input_schema: %{
      type: "object",
      properties: %{...},
      required: [...]
    }
  }
  """
  @spec to_anthropic(Tool.t()) :: map()
  def to_anthropic(tool) do
    # Convert from OpenAI format to Anthropic format
    openai_schema = Tool.to_openai_schema(tool)
    func = openai_schema["function"]

    %{
      name: func["name"],
      description: func["description"] || "No description provided",
      input_schema: convert_to_atom_keys(func["parameters"] || %{})
    }
  end

  @doc """
  Convert a list of `Nous.Tool` structs into the schema format expected by `provider`.

  Uses `to_anthropic/1` for `:anthropic`, `to_gemini/1` for `:vertex_ai` and `:gemini`,
  and `Nous.Tool.to_openai_schema/1` for all other OpenAI-compatible providers.
  """
  @spec convert_tools_for_provider(atom(), [Tool.t()]) :: [map()]
  def convert_tools_for_provider(:anthropic, tools) do
    Enum.map(tools, &to_anthropic/1)
  end

  def convert_tools_for_provider(provider, tools) when provider in [:vertex_ai, :gemini] do
    Enum.map(tools, &to_gemini/1)
  end

  def convert_tools_for_provider(_provider, tools) do
    Enum.map(tools, &Tool.to_openai_schema/1)
  end

  @doc """
  Strip the source provider's tool settings and re-convert tool schemas for
  `target_provider` when falling back across providers.

  Returns `model_settings` unchanged when `target_provider == source_provider`.
  """
  @spec rebuild_tool_settings(atom(), atom(), map(), [Tool.t()]) :: map()
  def rebuild_tool_settings(provider, provider, model_settings, _all_tools), do: model_settings

  def rebuild_tool_settings(target_provider, _source_provider, model_settings, all_tools) do
    base_settings =
      model_settings
      |> Map.delete(:tools)
      |> Map.delete(:tool_choice)
      |> Map.delete(:response_format)

    if Enum.empty?(all_tools) do
      base_settings
    else
      Map.put(base_settings, :tools, convert_tools_for_provider(target_provider, all_tools))
    end
  end

  # Convert string keys to atom keys recursively for Anthropic
  # Only converts well-known schema keys to atoms for safety
  defp convert_to_atom_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} ->
      key = safe_string_to_atom(k)
      value = convert_to_atom_keys(v)
      {key, value}
    end)
  end

  defp convert_to_atom_keys(list) when is_list(list) do
    Enum.map(list, &convert_to_atom_keys/1)
  end

  defp convert_to_atom_keys(value), do: value

  # Safely convert string to atom - only converts known schema keys
  defp safe_string_to_atom(string) when is_binary(string) do
    # Whitelist of known JSON schema keys that are safe to convert to atoms
    case string do
      "type" -> :type
      "properties" -> :properties
      "required" -> :required
      "items" -> :items
      "description" -> :description
      "enum" -> :enum
      "default" -> :default
      "minimum" -> :minimum
      "maximum" -> :maximum
      "minLength" -> :minLength
      "maxLength" -> :maxLength
      "pattern" -> :pattern
      "format" -> :format
      "additionalProperties" -> :additionalProperties
      # Keep unknown keys as strings to prevent atom exhaustion
      _ -> string
    end
  end

  defp safe_string_to_atom(other), do: other
end
