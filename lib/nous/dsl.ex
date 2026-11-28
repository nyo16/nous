defmodule Nous.DSL do
  @moduledoc """
  Define a named agent in a script, function or IEx session. The block returns
  a regular `Nous.Agent`.

      import Nous.DSL

      agent "Trip calculator" do
        model "openai:gpt-4o-mini"
        instructions "Round distances to one decimal place."
        prompt "How many miles is a 42.2 km marathon?"
        tool miles(km: :number), fn km -> km * 0.621371 end
        fallback ["ollama:qwen3"]
      end

  Declare one primary `model`. The optional `fallback` list sets the order in
  which the runner tries other models. `prompt` sets the default user message
  for `Nous.run/1`. An explicit input overrides it for one run.

  Use `tool MyApp.Search` for a behaviour module, a function capture or a
  previously built tool. Repeated `tool` and `plugin` declarations keep their
  order. Lists can be written as `tools [Search, Fetch]` or `plugins [Memory]`.
  Select remote tools with `mcp docs: [:search, :fetch]`.

  Additional fields include `model_settings`, `max_iterations`, `retries`
  and `parallel_tool_calls`. Pass additional `Nous.new/2` options after the
  name, e.g. `agent "Local assistant", base_url: url do ... end`.

  Load a file definition with `Nous.load_agent/2`.
  """

  alias Nous.Agent.Definition

  @single [
    :model,
    :instructions,
    :prompt,
    :fallback,
    :mcp,
    :model_settings,
    :max_iterations,
    :retries,
    :parallel_tool_calls
  ]
  @many [tool: :tools, tools: :tools, plugin: :plugins, plugins: :plugins]
  @collection_fields Keyword.keys(@many)

  @doc "Build an agent from the declarations in the block."
  defmacro agent(name, opts \\ [], do: block) do
    lines =
      case block do
        {:__block__, _, lines} -> lines
        nil -> []
        line -> [line]
      end

    fields = Enum.map(lines, &field!/1)

    quote do
      Nous.DSL.__agent__(unquote(name), unquote(opts), unquote(fields))
    end
  end

  @doc false
  def __agent__(name, opts, fields) do
    options =
      ([name: name] ++ opts ++ fields)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn
        {key, values} when key in [:tools, :plugins] ->
          {key, Enum.flat_map(values, &List.wrap/1)}

        {:model_settings, [settings]} when is_list(settings) ->
          {:model_settings, Map.new(settings)}

        {key, [value]} ->
          {key, value}

        {key, _} ->
          raise ArgumentError, "duplicate agent field #{key}"
      end)

    {model, options} = Keyword.pop(options, :model)
    Definition.build!(model, options)
  end

  defp field!({key, _, [value]}) when key in @single, do: {key, value}

  defp field!({key, _, [value]}) when key in @collection_fields,
    do: {Keyword.fetch!(@many, key), value}

  defp field!({:tool, _, [signature, description, [do: body]]}),
    do: {:tools, block_tool!(signature, description, body)}

  defp field!({:tool, _, [signature, function]}),
    do: {:tools, lambda_tool!(signature, function)}

  defp field!(other),
    do: raise(ArgumentError, "unknown agent declaration: #{Macro.to_string(other)}")

  @doc """
  Build a reusable tool from a positional function. Parameters are required
  and passed to the function in declaration order. The signature sets the
  public tool name.

      tool miles(km: :number), fn km -> km * 0.621371 end
  """
  defmacro tool(signature, function), do: lambda_tool!(signature, function)

  @doc """
  Build an inline tool with a description. Each named parameter is required
  and bound inside the body. Types are `:string`, `:integer`, `:number`,
  `:boolean`, `:array` and `:object`. Use `Nous.Tool.Schema` for optional
  parameters, execution context and approval metadata.

      tool greet(name: :string), "Greet someone" do
        "Hello, " <> name
      end
  """
  defmacro tool(signature, description, do: body), do: block_tool!(signature, description, body)

  defp lambda_tool!(signature, function) do
    {name, keys, schema} = signature!(signature)

    quote do
      Nous.DSL.__lambda_tool__(
        unquote(name),
        unquote(Enum.map(keys, &Atom.to_string/1)),
        unquote(Macro.escape(schema)),
        unquote(function)
      )
    end
  end

  @doc false
  def __lambda_tool__(name, keys, schema, fun) do
    unless is_function(fun, length(keys)) do
      raise ArgumentError, "tool #{name} expects a function of arity #{length(keys)}"
    end

    Nous.Tool.from_function(fn args -> apply(fun, Enum.map(keys, &Map.fetch!(args, &1))) end,
      name: name,
      description: name,
      parameters: schema
    )
  end

  defp block_tool!(signature, description, body) do
    {name, keys, schema} = signature!(signature)
    pattern = {:%{}, [], Enum.map(keys, &{Atom.to_string(&1), Macro.var(&1, nil)})}

    quote do
      Nous.Tool.from_function(fn unquote(pattern) -> unquote(body) end,
        name: unquote(name),
        description: unquote(description),
        parameters: unquote(Macro.escape(schema))
      )
    end
  end

  defp signature!({name, _, args}) when is_atom(name) and is_list(args) do
    params =
      case args do
        [] -> []
        [params] when is_list(params) -> params
        _ -> raise ArgumentError, "expected named tool parameters, e.g. search(query: :string)"
      end

    unless Keyword.keyword?(params) and Enum.uniq_by(params, &elem(&1, 0)) == params do
      raise ArgumentError, "tool parameters must have unique names"
    end

    definitions =
      Enum.map(params, fn {key, type} ->
        unless type in [:string, :integer, :number, :boolean, :array, :object] do
          raise ArgumentError, "unsupported type #{Macro.to_string(type)} for parameter #{key}"
        end

        %{name: key, type: type, required: true, doc: nil}
      end)

    {Atom.to_string(name), Keyword.keys(params), Nous.Tool.Schema.build_json_schema(definitions)}
  end

  defp signature!(_),
    do: raise(ArgumentError, "expected a tool signature, e.g. search(query: :string)")
end
