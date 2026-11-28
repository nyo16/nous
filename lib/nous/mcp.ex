defmodule Nous.MCP do
  @moduledoc """
  Discovers selected MCP tools under a run's current authorization.

  Register application-owned connection modules in trusted configuration.

      config :nous, :mcp,
        docs: MyApp.DocsConnection,
        helpdesk: [connection: MyApp.HelpdeskConnection, requires_approval: ["update_ticket"]]

  `:requires_approval` accepts a boolean or a list of remote name strings.
  The default is `false`. MCP annotations cannot change this setting. Normal
  Nous permission rules also apply to the qualified name, e.g.
  `helpdesk__update_ticket`.

  The run discovers a fresh catalog and reauthorizes each call. Errors carry
  `{:mcp, connection_alias, reason}`. A missing registration, an empty
  catalog, and a missing selected name have distinct reasons. See
  `Nous.MCP.Adapter` for remote failure and transport error semantics.

  Selected tools must supply an object input schema. Nous validates arguments
  after approval edits, including nested required fields, additional properties,
  array items, type unions, numeric and size bounds, enum, const, boolean
  subschemas, and allOf/anyOf/oneOf/not. An unsupported assertion, such as
  `$ref`, `pattern` or `format`, fails discovery with
  `{:invalid_descriptor, remote_name}`. Invalid arguments fail locally with
  `:invalid_arguments`.
  """

  alias Nous.{RunContext, Tool}
  alias Nous.MCP.InputSchema

  @type selections :: %{optional(String.t()) => [String.t()]}
  @type error :: {:mcp, String.t(), atom() | {atom(), String.t()}}

  @doc """
  Build selected tools for this run using its authorized connections.

  For direct use, set `mcp_grants:` when constructing the `RunContext`.
  Requested selections must be a subset of those grants. Each tool checks
  the invocation context's grants again before resolving its client.
  """
  @spec tools(selections(), RunContext.t()) :: {:ok, [Tool.t()]} | {:error, error()}
  def tools(selections, %RunContext{} = ctx) when is_map(selections) do
    selections
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, []}, fn {server, names}, {:ok, acc} ->
      case discover(server, names, ctx) do
        {:ok, tools} -> {:cont, {:ok, Enum.reverse(tools, acc)}}
        {:error, reason} -> {:halt, {:error, {:mcp, server, reason}}}
      end
    end)
    |> case do
      {:ok, tools} -> {:ok, Enum.reverse(tools)}
      error -> error
    end
  end

  defp discover(server, names, ctx) do
    with :ok <- validate_names(server, names),
         :ok <- check_grants(ctx, server, names),
         {:ok, {connection, approvals}} <- registration(server),
         {:ok, client} <- connect(connection, ctx),
         {:ok, catalog} <- list_pages(client, MapSet.new(names), nil, MapSet.new(), %{}, false) do
      build_tools(names, catalog, server, connection, approvals)
    end
  end

  defp check_grants(ctx, server, names) do
    allowed = Map.get(ctx.mcp_grants, server, [])
    if Enum.all?(names, &(&1 in allowed)), do: :ok, else: {:error, :forbidden}
  end

  @doc false
  def validate_names(server, names) do
    cond do
      not is_binary(server) or server == "" or String.contains?(server, "__") or
          String.ends_with?(server, "_") ->
        {:error, :invalid_alias}

      not is_list(names) or names == [] ->
        {:error, :invalid_selection}

      length(names) != MapSet.size(MapSet.new(names)) ->
        {:error, :duplicate_selection}

      Enum.any?(names, fn name ->
        not is_binary(name) or name == "" or
            not Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_-]{0,63}\z/, server <> "__" <> name)
      end) ->
        {:error, :invalid_tool_name}

      true ->
        :ok
    end
  end

  defp registration(server) do
    registry = Application.get_env(:nous, :mcp, [])

    entries = for {key, entry} <- registry, to_string(key) == server, do: entry

    case entries do
      [] -> {:error, :unknown_connection}
      [entry] -> connection_config(entry)
      _ -> {:error, :ambiguous_connection}
    end
  end

  defp connection_config(module) when is_atom(module) and not is_nil(module),
    do: {:ok, {module, false}}

  defp connection_config(opts) when is_list(opts) do
    connection = opts[:connection]
    approvals = Keyword.get(opts, :requires_approval, false)

    if is_atom(connection) and not is_nil(connection) and
         (is_boolean(approvals) or (is_list(approvals) and Enum.all?(approvals, &is_binary/1))) do
      {:ok, {connection, approvals}}
    else
      {:error, :invalid_connection}
    end
  end

  defp connection_config(_), do: {:error, :invalid_connection}

  defp connect(connection, ctx) do
    case callback(fn -> connection.connect(ctx) end, :unavailable) do
      {:ok, {adapter, _handle}} = client when is_atom(adapter) -> client
      {:error, _} = error -> error
      _ -> {:error, :unavailable}
    end
  end

  defp list_pages({adapter, handle} = client, selected, cursor, seen, catalog, any?) do
    case callback(fn -> adapter.list_tools(handle, cursor) end, :unavailable) do
      {:ok, descriptors, next} when is_list(descriptors) and (is_nil(next) or is_binary(next)) ->
        with {:ok, catalog} <- index_page(descriptors, selected, catalog) do
          any? = any? or descriptors != []

          cond do
            is_nil(next) and not any? -> {:error, :empty_catalog}
            is_nil(next) -> {:ok, catalog}
            MapSet.member?(seen, next) -> {:error, :repeated_cursor}
            true -> list_pages(client, selected, next, MapSet.put(seen, next), catalog, any?)
          end
        end

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_catalog}
    end
  end

  defp index_page(descriptors, selected, catalog) do
    Enum.reduce_while(descriptors, {:ok, catalog}, fn
      %{"name" => name} = descriptor, {:ok, acc} when is_binary(name) ->
        cond do
          Map.has_key?(acc, name) -> {:halt, {:error, {:duplicate_tool, name}}}
          MapSet.member?(selected, name) -> {:cont, {:ok, Map.put(acc, name, descriptor)}}
          true -> {:cont, {:ok, acc}}
        end

      _, _ ->
        {:halt, {:error, :invalid_catalog}}
    end)
  end

  defp build_tools(names, catalog, server, connection, approvals) do
    Enum.reduce_while(Enum.reverse(names), {:ok, []}, fn name, {:ok, acc} ->
      approval? = requires_approval?(approvals, name)

      case Map.fetch(catalog, name) do
        {:ok, %{"inputSchema" => %{"type" => "object"} = schema} = descriptor} ->
          description = Map.get(descriptor, "description", "")

          if is_binary(description) and String.valid?(description) and json_data?(schema) and
               InputSchema.supported?(schema) do
            tool = %Tool{
              module: __MODULE__,
              name: server <> "__" <> name,
              description: description,
              parameters: schema,
              requires_approval: approval?,
              retries: 0,
              # MCP validates the exact wire schema inside the wrapper after approval.
              validate_args: false,
              function: fn ctx, args ->
                invoke(server, connection, name, approval?, schema, ctx, args)
              end
            }

            {:cont, {:ok, [tool | acc]}}
          else
            {:halt, {:error, {:invalid_descriptor, name}}}
          end

        {:ok, _} ->
          {:halt, {:error, {:invalid_descriptor, name}}}

        :error ->
          {:halt, {:error, {:missing_tool, name}}}
      end
    end)
  end

  defp requires_approval?(setting, _) when is_boolean(setting), do: setting
  defp requires_approval?(names, name), do: name in names

  defp invoke(server, connection, name, approval?, schema, ctx, args) do
    with :ok <- check_grants(ctx, server, [name]),
         :ok <- validate_arguments(args, schema),
         {:ok, {current_connection, approvals}} <- registration(server),
         true <-
           current_connection == connection and
             (approval? or not requires_approval?(approvals, name)),
         {:ok, {adapter, handle}} <- connect(connection, ctx),
         {:ok, data} <-
           callback(fn -> adapter.call_tool(handle, name, args) end, :unknown_outcome),
         {:ok, _text} = result <- render_result(data) do
      result
    else
      false -> {:error, {:mcp, server, :forbidden}}
      {:error, reason} -> {:error, {:mcp, server, reason}}
      _ -> {:error, {:mcp, server, :unknown_outcome}}
    end
  end

  defp validate_arguments(args, schema) do
    if is_map(args) and json_data?(args) and InputSchema.matches?(schema, args),
      do: :ok,
      else: {:error, :invalid_arguments}
  end

  # Keep MCP data out of the runner's trusted context-update return shapes.
  defp render_result(data) when is_binary(data) do
    if String.valid?(data), do: {:ok, data}, else: {:error, :invalid_result}
  end

  defp render_result(data) do
    if json_data?(data), do: {:ok, JSON.encode!(data)}, else: {:error, :invalid_result}
  end

  defp json_data?(value) when is_binary(value), do: String.valid?(value)
  defp json_data?(value) when is_number(value) or is_boolean(value) or is_nil(value), do: true
  defp json_data?(value) when is_list(value), do: Enum.all?(value, &json_data?/1)

  defp json_data?(value) when is_map(value) and not is_struct(value),
    do: Enum.all?(value, fn {k, v} -> is_binary(k) and String.valid?(k) and json_data?(v) end)

  defp json_data?(_), do: false

  # Adapter exceptions and transport terms may contain headers, handles or
  # tokens. Only stable public reasons may cross into telemetry or a result.
  defp callback(fun, fallback) do
    case fun.() do
      {:error, reason}
      when reason in [
             :unauthenticated,
             :authorization_required,
             :forbidden,
             :unavailable,
             :remote_error,
             :unknown_outcome
           ] ->
        {:error, reason}

      {:error, _} ->
        {:error, fallback}

      success ->
        success
    end
  catch
    _, _ -> {:error, fallback}
  end
end
