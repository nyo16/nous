defmodule Nous.Agent.Definition do
  @moduledoc false

  alias Nous.{Agent, Tool}

  @connection_options [
    :api_key,
    :base_url,
    :headers,
    :organization,
    :project,
    :receive_timeout,
    :enable_long_context,
    :beta,
    :stream_normalizer,
    :llamacpp_model,
    :default_settings
  ]

  @spec load(Path.t(), keyword()) :: {:ok, Agent.t()} | {:error, Exception.t()}
  def load(path, opts) do
    {:ok, load!(path, opts)}
  rescue
    error in [ArgumentError, File.Error] -> {:error, error}
  end

  @spec load!(Path.t(), keyword()) :: Agent.t()
  def load!(path, opts) do
    opts = Keyword.validate!(opts, [:tools, :plugins, :model_options, :mcp, :permissions])
    data = read!(path)
    unless is_map(data), do: raise(ArgumentError, "expected an agent object")
    {model, fields} = Map.pop(data, "model")
    options = Enum.map(fields, &field!(&1, opts))
    connection = Keyword.validate!(Keyword.get(opts, :model_options, []), @connection_options)

    policy =
      case Keyword.get(opts, :permissions) do
        nil -> []
        %Nous.Permissions.Policy{} = policy -> [permissions: policy]
        _ -> raise ArgumentError, ":permissions expects a Nous.Permissions.Policy"
      end

    build!(model, connection ++ policy ++ options)
  rescue
    error in ArgumentError ->
      reraise ArgumentError.exception("#{path}: #{Exception.message(error)}"), __STACKTRACE__
  end

  def build!(model, opts) do
    model = model!(model, "model")

    if Keyword.has_key?(opts, :name) do
      name = opts[:name]

      unless is_binary(name) and String.trim(name) != "",
        do: raise(ArgumentError, "name expects a nonempty string")
    end

    opts =
      Keyword.update(opts, :fallback, [], fn
        values when is_list(values) ->
          Enum.map(values, fn
            %Nous.Model{} = model -> model
            value -> model!(value, "fallback")
          end)

        _ ->
          raise ArgumentError, "fallback expects a list of models"
      end)

    Agent.new(model, Keyword.put(opts, :validate_tool_names, true))
  end

  # Trusted Elixir callers may use atoms as shorthand. File entries must be
  # strings and each selection is checked against the caller's explicit grants.
  def normalize_mcp!(selectors) when is_non_struct_map(selectors) or is_list(selectors) do
    Enum.reduce(selectors, %{}, fn
      {key, values}, acc when is_list(values) ->
        name = selector_name!(key)
        names = Enum.map(values, &selector_name!/1)
        if Map.has_key?(acc, name), do: raise(ArgumentError, "duplicate mcp connection #{name}")
        if names != Enum.uniq(names), do: raise(ArgumentError, "duplicate mcp tool in #{name}")

        case Nous.MCP.validate_names(name, names) do
          :ok -> Map.put(acc, name, names)
          {:error, reason} -> raise ArgumentError, "invalid mcp selection for #{name}: #{reason}"
        end

      _, _ ->
        raise ArgumentError, "mcp expects connection names mapped to lists of tool names"
    end)
  end

  def normalize_mcp!(_), do: raise(ArgumentError, "mcp expects a map or keyword list")

  defp selector_name!(value) when is_binary(value) and byte_size(value) > 0, do: value

  defp selector_name!(value) when is_atom(value) and value not in [false, true, nil],
    do: Atom.to_string(value)

  defp selector_name!(_), do: raise(ArgumentError, "mcp expects a connection or tool name")

  defp read!(path) do
    case String.downcase(Path.extname(path)) do
      ".json" ->
        source = File.read!(path)
        finish = fn pairs, acc -> {unique_object!(pairs), acc} end

        case JSON.decode(source, nil, object_finish: finish) do
          {data, nil, ""} -> data
          {:error, reason} -> raise ArgumentError, "invalid JSON: #{inspect(reason)}"
          {_data, nil, _rest} -> raise ArgumentError, "invalid JSON: trailing content"
        end

      ext when ext in [".yaml", ".yml"] ->
        source = read_yaml_source!(path)
        yaml_document!(source)

      _ ->
        raise ArgumentError, "expected a .yaml, .yml or .json file"
    end
  end

  defp read_yaml_source!(path) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} ->
        max_bytes = Nous.YAML.max_bytes()

        if max_bytes != :infinity and size > max_bytes do
          raise ArgumentError,
                "invalid YAML: YAML input exceeds maximum size of #{max_bytes} bytes (got #{size} bytes)"
        end

        File.read!(path)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read file", path: path
    end
  end

  defp yaml_document!(source) do
    case Nous.YAML.read_all_from_string(source, reject_duplicate_keys: true) do
      {:ok, [data]} ->
        data

      {:ok, _} ->
        raise ArgumentError, "expected one YAML document"

      {:error, %YamlElixir.ParsingError{type: :duplicate_key, message: msg}} ->
        raise ArgumentError, msg

      {:error, error} ->
        raise ArgumentError, "invalid YAML: #{Exception.message(error)}"
    end
  end

  defp unique_object!(fields) do
    object = Map.new(fields)

    if map_size(object) != length(fields) do
      [key | _] = Enum.map(fields, &elem(&1, 0)) -- Map.keys(object)
      raise ArgumentError, "duplicate field #{inspect(key)}"
    end

    object
  end

  defp field!({"name", value}, _) when is_binary(value), do: {:name, value}
  defp field!({"prompt", value}, _) when is_binary(value), do: {:prompt, value}
  defp field!({"instructions", value}, _) when is_binary(value), do: {:instructions, value}
  defp field!({"retries", value}, _) when is_integer(value) and value >= 0, do: {:retries, value}

  defp field!({"max_iterations", value}, _) when is_integer(value) and value > 0,
    do: {:max_iterations, value}

  defp field!({"parallel_tool_calls", value}, _) when is_boolean(value),
    do: {:parallel_tool_calls, value}

  defp field!({"model_settings", value}, _) when is_map(value),
    do: {:model_settings, Map.new(value, &setting!/1)}

  defp field!({"fallback", value}, _), do: {:fallback, value}

  defp field!({"mcp", value}, opts) when is_map(value) do
    grants = normalize_mcp!(Keyword.get(opts, :mcp, %{}))

    Enum.each(value, fn {name, names} ->
      unless is_binary(name) and is_list(names) and Map.has_key?(grants, name) do
        raise ArgumentError, "unknown or invalid mcp connection #{inspect(name)}"
      end

      Enum.each(names, fn tool ->
        unless is_binary(tool) and tool in grants[name] do
          raise ArgumentError, "unknown mcp tool #{inspect(tool)} for #{inspect(name)}"
        end
      end)
    end)

    {:mcp, value}
  end

  defp field!({"tools", value}, opts) do
    available = Keyword.get(opts, :tools, [])

    unless is_list(available),
      do: raise(ArgumentError, ":tools expects a list of available tools")

    tools =
      Enum.map(available, fn
        %Tool{} = tool -> tool
        module when is_atom(module) -> Tool.from_module(module)
        _ -> raise ArgumentError, ":tools expects tool modules or Nous.Tool structs"
      end)

    registry = Map.new(tools, &{&1.name, &1})

    if map_size(registry) != length(tools),
      do: raise(ArgumentError, "duplicate registered tool name")

    {:tools, resolve!(value, registry, "tool")}
  end

  defp field!({"plugins", value}, opts) do
    plugins = Keyword.get(opts, :plugins, %{})
    unless is_map(plugins), do: raise(ArgumentError, ":plugins expects a map of names to modules")
    {:plugins, resolve!(value, plugins, "plugin")}
  end

  defp field!({key, _}, _),
    do: raise(ArgumentError, "unknown or invalid agent field #{inspect(key)}")

  defp setting!({"temperature", n}) when is_number(n), do: {:temperature, n}
  defp setting!({"max_tokens", n}) when is_integer(n) and n > 0, do: {:max_tokens, n}
  defp setting!({"top_p", n}) when is_number(n), do: {:top_p, n}

  defp setting!({key, _}),
    do: raise(ArgumentError, "unknown or invalid model_settings field #{inspect(key)}")

  defp model!(value, field) do
    with true <- is_binary(value),
         [provider, model] when provider != "" and model != "" <-
           String.split(value, ":", parts: 2) do
      value
    else
      _ -> raise ArgumentError, "#{field} expects a provider:model string"
    end
  end

  defp resolve!(value, registry, kind) do
    Enum.map(one_or_many(value), fn name ->
      with true <- is_binary(name), {:ok, entry} <- Map.fetch(registry, name) do
        entry
      else
        _ -> raise ArgumentError, "unknown #{kind} #{inspect(name)}"
      end
    end)
  end

  defp one_or_many(values) when is_list(values), do: values
  defp one_or_many(value), do: [value]
end
