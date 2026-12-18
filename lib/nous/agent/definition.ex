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

  @limits [
    :allowed_models,
    :allowed_providers,
    :max_iterations,
    :max_retries,
    :max_tokens,
    :max_fallbacks
  ]

  @doc """
  Load a YAML or JSON definition, returning `{:ok, agent}` or `{:error, exception}`.

  Host restrictions are optional and cannot be set by the file. Both the primary
  model and every fallback must match each supplied allow-list: `:allowed_models`
  lists exact `"provider:model"` strings, and `:allowed_providers` lists provider
  prefixes as strings or atoms. An empty list permits no models.

  `:max_iterations` and `:max_tokens` take positive integer ceilings;
  `:max_retries` and `:max_fallbacks` allow zero as well. Larger file settings
  are rejected. If omitted by the file, iterations and retries use the lower
  of the normal default and the ceiling; `model_settings.max_tokens` uses the
  ceiling. These restrictions apply at load time, not to later run overrides.
  """
  @spec load(Path.t(), keyword()) :: {:ok, Agent.t()} | {:error, Exception.t()}
  def load(path, opts) do
    {:ok, load!(path, opts)}
  rescue
    error in [ArgumentError, File.Error] -> {:error, error}
  end

  @doc "Like `load/2`, but raises on an unreadable file or invalid definition."
  @spec load!(Path.t(), keyword()) :: Agent.t()
  def load!(path, opts) do
    opts =
      Keyword.validate!(opts, [:tools, :plugins, :model_options, :mcp, :permissions] ++ @limits)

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

    build!(model, connection ++ policy ++ options, Keyword.take(opts, @limits))
  rescue
    error in ArgumentError ->
      reraise ArgumentError.exception("#{path}: #{Exception.message(error)}"), __STACKTRACE__
  end

  def build!(model, opts), do: build!(model, opts, [])

  defp build!(model, opts, limits) do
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

    opts = Enum.reduce(limits, opts, &restrict!(&1, model, &2))
    Agent.new(model, Keyword.put(opts, :validate_tool_names, true))
  end

  defp restrict!({key, allowed}, model, opts) when key in [:allowed_models, :allowed_providers] do
    unless is_list(allowed), do: raise(ArgumentError, "#{inspect(key)} expects a list")

    allowed =
      Enum.map(allowed, fn
        name when is_binary(name) ->
          name

        name
        when key == :allowed_providers and is_atom(name) and name not in [true, false, nil] ->
          Atom.to_string(name)

        _ ->
          raise ArgumentError, "invalid entry in #{inspect(key)}"
      end)

    Enum.each([model | opts[:fallback]], fn name ->
      candidate = if key == :allowed_models, do: name, else: hd(String.split(name, ":", parts: 2))

      unless candidate in allowed,
        do: raise(ArgumentError, "model #{inspect(name)} is not in #{inspect(key)}")
    end)

    opts
  end

  defp restrict!({key, limit}, _model, opts) do
    minimum = if key in [:max_retries, :max_fallbacks], do: 0, else: 1

    unless is_integer(limit) and limit >= minimum,
      do: raise(ArgumentError, "#{inspect(key)} expects an integer >= #{minimum}")

    case key do
      :max_fallbacks ->
        check_limit!(length(opts[:fallback]), key, limit)
        opts

      :max_tokens ->
        settings = Keyword.get(opts, :model_settings, %{})
        tokens = check_limit!(Map.get(settings, :max_tokens, limit), key, limit)
        Keyword.put(opts, :model_settings, Map.put(settings, :max_tokens, tokens))

      :max_iterations ->
        Keyword.update(opts, :max_iterations, min(10, limit), &check_limit!(&1, key, limit))

      :max_retries ->
        Keyword.update(opts, :retries, min(1, limit), &check_limit!(&1, key, limit))
    end
  end

  defp check_limit!(value, key, limit) do
    if value > limit, do: raise(ArgumentError, "definition exceeds #{inspect(key)} (#{limit})")
    value
  end

  # Trusted Elixir callers may use atoms as shorthand. File entries must be
  # strings and each selection is checked against the caller's explicit grants.
  defdelegate normalize_mcp!(selectors), to: Nous.MCP

  defp read!(path) do
    case String.downcase(Path.extname(path)) do
      ".json" ->
        source = read_bounded_json!(path)
        finish = fn pairs, acc -> {unique_object!(pairs), acc} end

        case JSON.decode(source, nil, object_finish: finish) do
          {data, nil, ""} -> data
          {:error, reason} -> raise ArgumentError, "invalid JSON: #{inspect(reason)}"
          {_data, nil, _rest} -> raise ArgumentError, "invalid JSON: trailing content"
        end

      ext when ext in [".yaml", ".yml"] ->
        read_yaml_document!(path)

      _ ->
        raise ArgumentError, "expected a .yaml, .yml or .json file"
    end
  end

  defp read_bounded_json!(path) do
    case Nous.YAML.read_regular_file(path) do
      {:ok, content} ->
        content

      {:error, {:max_bytes_exceeded, size, limit}} ->
        raise ArgumentError,
              "invalid JSON: input exceeds maximum size of #{limit} bytes (got #{size} bytes)"

      {:error, {:not_regular_file, type}} ->
        raise ArgumentError, "expected a regular file, got #{type}"

      {:error, {:file, reason}} ->
        raise File.Error, reason: reason, action: "read file", path: path
    end
  end

  defp read_yaml_document!(path) do
    case Nous.YAML.read_all_from_file(path, reject_duplicate_keys: true) do
      {:ok, [data]} ->
        data

      {:ok, _} ->
        raise ArgumentError, "expected one YAML document"

      {:error, %YamlElixir.ParsingError{type: :duplicate_key, message: msg}} ->
        raise ArgumentError, msg

      {:error, %YamlElixir.FileNotFoundError{message: msg}} ->
        case File.stat(path) do
          {:error, reason} ->
            raise File.Error, reason: reason, action: "read file", path: path

          _ ->
            raise ArgumentError, "invalid YAML: #{msg}"
        end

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
