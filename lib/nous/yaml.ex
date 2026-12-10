defmodule Nous.YAML do
  @moduledoc false

  require Record
  Record.defrecordp(:file_info, Record.extract(:file_info, from_lib: "kernel/include/file.hrl"))

  @read_chunk_bytes 65_536
  @default_max_bytes 5_242_880
  @default_max_nodes 100_000

  @yamerl_options [
    detailed_constr: true,
    str_node_as_binary: true,
    keep_duplicate_keys: true
  ]

  @doc false
  @spec max_bytes(keyword()) :: pos_integer() | :infinity
  def max_bytes(opts \\ []) do
    value =
      Keyword.get_lazy(opts, :max_bytes, fn ->
        Application.get_env(:nous, :yaml_max_bytes, @default_max_bytes)
      end)

    validate_limit!(value, :max_bytes)
  end

  @doc false
  @spec max_nodes(keyword()) :: pos_integer() | :infinity
  def max_nodes(opts \\ []) do
    value =
      Keyword.get_lazy(opts, :max_nodes, fn ->
        Application.get_env(:nous, :yaml_max_nodes, @default_max_nodes)
      end)

    validate_limit!(value, :max_nodes)
  end

  @doc false
  @spec read_from_string(String.t(), keyword()) :: {:ok, term()} | {:error, Exception.t()}
  def read_from_string(string, opts \\ []) when is_binary(string) and is_list(opts) do
    validate_no_atoms!(opts)
    limit = max_bytes(opts)
    nodes = max_nodes(opts)

    with :ok <- check_size(byte_size(string), limit) do
      if Keyword.get(opts, :reject_duplicate_keys, false) do
        with {:ok, docs} <- read_all_strict_unique(string, opts, nodes) do
          {:ok, List.last(docs) || %{}}
        end
      else
        YamlElixir.read_from_string(string, yaml_elixir_opts(opts, nodes))
      end
    end
  end

  @doc false
  @spec read_all_from_string(String.t(), keyword()) :: {:ok, [term()]} | {:error, Exception.t()}
  def read_all_from_string(string, opts \\ []) when is_binary(string) and is_list(opts) do
    validate_no_atoms!(opts)
    limit = max_bytes(opts)
    nodes = max_nodes(opts)

    with :ok <- check_size(byte_size(string), limit) do
      if Keyword.get(opts, :reject_duplicate_keys, false) do
        read_all_strict_unique(string, opts, nodes)
      else
        YamlElixir.read_all_from_string(string, yaml_elixir_opts(opts, nodes))
      end
    end
  end

  @doc false
  @spec read_from_file(Path.t(), keyword()) :: {:ok, term()} | {:error, Exception.t()}
  def read_from_file(path, opts \\ []) when is_binary(path) and is_list(opts) do
    with {:ok, content} <- read_bounded_file(path, max_bytes(opts)) do
      read_from_string(content, opts)
    end
  end

  @doc false
  @spec read_all_from_file(Path.t(), keyword()) :: {:ok, [term()]} | {:error, Exception.t()}
  def read_all_from_file(path, opts \\ []) when is_binary(path) and is_list(opts) do
    with {:ok, content} <- read_bounded_file(path, max_bytes(opts)) do
      read_all_from_string(content, opts)
    end
  end

  @doc false
  @spec read_regular_file(Path.t(), pos_integer() | :infinity) ::
          {:ok, binary()}
          | {:error, {:max_bytes_exceeded, non_neg_integer(), pos_integer()}}
          | {:error, {:not_regular_file, atom()}}
          | {:error, {:file, :file.posix()}}
  def read_regular_file(path, limit \\ max_bytes()) when is_binary(path) do
    limit = validate_limit!(limit, :max_bytes)

    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, fd} ->
        try do
          case :file.read_file_info(fd) do
            {:ok, file_info(type: :regular)} ->
              read_fd_bounded(fd, limit)

            {:ok, file_info(type: type)} ->
              {:error, {:not_regular_file, type}}

            {:error, reason} ->
              {:error, {:file, reason}}
          end
        after
          :file.close(fd)
        end

      {:error, reason} ->
        {:error, {:file, reason}}
    end
  end

  defp read_bounded_file(path, limit) do
    case read_regular_file(path, limit) do
      {:ok, content} ->
        {:ok, content}

      {:error, {:max_bytes_exceeded, size, max}} ->
        check_size(size, max)

      {:error, {:not_regular_file, type}} ->
        {:error, %YamlElixir.FileNotFoundError{message: "expected a regular file, got #{type}"}}

      {:error, {:file, reason}} ->
        {:error, %YamlElixir.FileNotFoundError{message: to_string(:file.format_error(reason))}}
    end
  end

  defp read_fd_bounded(fd, :infinity), do: read_fd_unbounded(fd, [])
  defp read_fd_bounded(fd, limit), do: read_fd_chunks(fd, limit, 0, [])

  defp read_fd_unbounded(fd, acc) do
    case :file.read(fd, @read_chunk_bytes) do
      {:ok, chunk} -> read_fd_unbounded(fd, [chunk | acc])
      :eof -> {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
      {:error, reason} -> {:error, {:file, reason}}
    end
  end

  defp read_fd_chunks(fd, limit, total, acc) do
    to_read = min(@read_chunk_bytes, limit - total + 1)

    case :file.read(fd, to_read) do
      {:ok, chunk} ->
        new_total = total + byte_size(chunk)

        if new_total > limit do
          {:error, {:max_bytes_exceeded, new_total, limit}}
        else
          read_fd_chunks(fd, limit, new_total, [chunk | acc])
        end

      :eof ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

      {:error, reason} ->
        {:error, {:file, reason}}
    end
  end

  defp check_size(_size, :infinity), do: :ok
  defp check_size(size, limit) when size <= limit, do: :ok

  defp check_size(size, limit) do
    {:error,
     %YamlElixir.ParsingError{
       type: :max_bytes_exceeded,
       message: "YAML input exceeds maximum size of #{limit} bytes (got #{size} bytes)"
     }}
  end

  defp validate_no_atoms!(opts) do
    if Keyword.get(opts, :atoms, false) do
      raise ArgumentError, ":atoms option is not supported for atom-table safety"
    end
  end

  defp yaml_elixir_opts(opts, nodes) do
    opts
    |> Keyword.drop([:atoms, :max_bytes, :reject_duplicate_keys])
    |> Keyword.put(:max_nodes, nodes)
    |> Keyword.put(:erlang_atom_only_if_exist, true)
  end

  defp validate_limit!(:infinity, _key), do: :infinity
  defp validate_limit!(limit, _key) when is_integer(limit) and limit > 0, do: limit

  defp validate_limit!(other, key) do
    raise ArgumentError,
          "expected #{inspect(key)} to be a positive integer or :infinity, got: #{inspect(other)}"
  end

  # Single-pass yamerl parse that rejects duplicate map keys at any depth while
  # preserving the distinction between empty mappings (%{}) and empty sequences ([]).
  defp read_all_strict_unique(string, opts, nodes) do
    _ = Application.start(:yamerl)

    yamerl_opts =
      opts
      |> Keyword.drop([:atoms, :max_bytes, :max_nodes, :reject_duplicate_keys])
      |> Keyword.merge(@yamerl_options)
      |> Keyword.put(:erlang_atom_only_if_exist, true)

    budget =
      case nodes do
        :infinity -> nil
        limit -> {:counters.new(1, []), limit}
      end

    docs =
      string
      |> :yamerl_constr.string(yamerl_opts)
      |> Enum.map(&convert_doc(&1, budget))

    {:ok, docs}
  catch
    {:yamerl_exception, [error | _]} ->
      {:error, YamlElixir.ParsingError.from_yamerl(error)}

    :error, %YamlElixir.ParsingError{} = error ->
      {:error, error}

    _, _ ->
      {:error, %YamlElixir.ParsingError{message: "malformed yaml"}}
  end

  defp convert_doc({:yamerl_doc, node}, budget), do: convert_node(node, budget)
  defp convert_doc(nil, _budget), do: %{}
  defp convert_doc(node, budget), do: convert_node(node, budget)

  defp convert_node(node, budget) do
    count_node!(budget)
    do_convert_node(node, budget)
  end

  defp do_convert_node({:yamerl_seq, tag, _t, _loc, seq, _n}, budget)
       when tag in [:yamerl_node_seq, :yamerl_node_seq_json] do
    Enum.map(seq, &convert_node(&1, budget))
  end

  defp do_convert_node({:yamerl_map, tag, _t, _loc, tuples}, budget)
       when tag in [:yamerl_node_map, :yamerl_node_map_json] do
    Enum.reduce(tuples, %{}, fn {key_node, val_node}, acc ->
      key = convert_node(key_node, budget)

      if Map.has_key?(acc, key) do
        raise YamlElixir.ParsingError,
          type: :duplicate_key,
          message: "duplicate field #{inspect(key)}"
      end

      Map.put(acc, key, convert_node(val_node, budget))
    end)
  end

  defp do_convert_node({:yamerl_null, tag, _t, _loc}, _budget)
       when tag in [:yamerl_node_null, :yamerl_node_null_json],
       do: nil

  defp do_convert_node({_element, _node_type, _tag, _loc, value}, _budget), do: value
  defp do_convert_node(nil, _budget), do: %{}

  defp count_node!(nil), do: :ok

  defp count_node!({counter, limit}) do
    :counters.add(counter, 1, 1)

    if :counters.get(counter, 1) > limit do
      raise YamlElixir.ParsingError,
        type: :max_nodes_exceeded,
        message:
          "YAML document expands to more than #{limit} nodes, " <>
            "probably through aliases of nested anchors"
    end

    :ok
  end
end
