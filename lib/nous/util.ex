defmodule Nous.Util.RedactedStruct do
  @moduledoc false
  defstruct [:module, :fields]

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Nous.Util.RedactedStruct{module: mod, fields: fields}, opts) do
      concat(["#", Inspect.Atom.inspect(mod, opts), "<", to_doc(fields, opts), ">"])
    end
  end
end

defmodule Nous.Util do
  # Internal shared helpers for Nous internals; not part of the public API.
  # Doctests run via `test/nous/util_test.exs`.
  @moduledoc false

  @doc """
  Convert a binary to an already-existing atom, returning `fallback` when no
  such atom exists.

  Never calls `String.to_atom/1`: these values are routinely
  attacker-controllable (persisted state, YAML files, provider responses),
  and minting atoms from them would exhaust the global atom table (atoms are
  not GC'd; node-wide DoS).

  Atoms (including `nil`) pass through unchanged; any other input returns
  `fallback`.

  ## Examples

      iex> Nous.Util.safe_existing_atom("ok")
      :ok

      iex> Nous.Util.safe_existing_atom("no_such_atom_xyz", "no_such_atom_xyz")
      "no_such_atom_xyz"

  """
  @spec safe_existing_atom(term(), term()) :: atom() | term()
  def safe_existing_atom(value, fallback \\ nil)

  def safe_existing_atom(value, _fallback) when is_atom(value), do: value

  def safe_existing_atom(value, fallback) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> fallback
  end

  def safe_existing_atom(_value, fallback), do: fallback

  @doc """
  Split a keyword list into `{gen_opts, init_opts}` for `GenServer.start_link/3`.

  `:name` (when present and non-nil) goes to the GenServer options; everything
  else is passed through as init options.

  ## Examples

      iex> Nous.Util.split_gen_opts(name: MyServer, foo: 1)
      {[name: MyServer], [foo: 1]}

  """
  @spec split_gen_opts(keyword()) :: {keyword(), keyword()}
  def split_gen_opts(opts) when is_list(opts) do
    case Keyword.pop(opts, :name) do
      {nil, rest} -> {[], rest}
      {name, rest} -> {[name: name], rest}
    end
  end

  @doc """
  Convert a map's top-level binary keys to already-existing atoms; keys with
  no existing atom stay binaries (downstream casts simply ignore them).

  Same atom-safety guarantees as `safe_existing_atom/2`.

  ## Examples

      iex> Nous.Util.atomize_keys(%{"name" => "a"})
      %{name: "a"}

  """
  @spec atomize_keys(map()) :: map()
  def atomize_keys(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_binary(k) -> {safe_existing_atom(k, k), v}
      {k, v} -> {k, v}
    end)
  end

  @doc """
  Returns `true` if `module` can be loaded and exports `fun/arity`.

  Prevents false negatives from bare `function_exported?/3` on not-yet-loaded
  modules under lazy code loading.
  """
  @spec exports?(module(), atom(), arity()) :: boolean()
  def exports?(module, fun, arity)
      when is_atom(module) and is_atom(fun) and is_integer(arity) and arity >= 0 do
    Code.ensure_loaded?(module) and function_exported?(module, fun, arity)
  end

  def exports?(_module, _fun, _arity), do: false

  @doc """
  Truncate binary or arbitrary terms for bounded log output.
  """
  @spec truncate_for_log(term(), pos_integer()) :: String.t()
  def truncate_for_log(data, max_bytes \\ 500)

  def truncate_for_log(data, max_bytes)
      when is_binary(data) and is_integer(max_bytes) and max_bytes > 0 do
    if byte_size(data) > max_bytes do
      String.slice(data, 0, max_bytes) <> "... (truncated)"
    else
      data
    end
  end

  def truncate_for_log(data, max_bytes) when is_integer(max_bytes) and max_bytes > 0 do
    inspect(data, limit: max_bytes)
  end

  @credential_compounds ~w(
    api_key apikey private_key access_key auth_token access_token
    refresh_token client_secret signing_key encryption_key master_key
    client_key session_key
  )
  @credential_segments ~w(
    token secret secrets password passwords passwd pwd passphrase
    authorization auth credential credentials bearer cookie cookies
    jwt headers userinfo
  )
  @counter_suffixes ~w(count limit budget)
  @safe_value_structs [Date, Time, DateTime, NaiveDateTime, Regex, Range, Version, Decimal]
  @principal_safe_keys [:tenant_id, :user_id, "tenant_id", "user_id"]

  @doc """
  Returns `true` if `key` looks credential-shaped (API keys, tokens, passwords,
  auth headers, secrets), while preserving non-secret token counters such as
  `:max_tokens` or `:token_count`.
  """
  @spec sensitive_key?(term()) :: boolean()
  def sensitive_key?(key) when is_atom(key) or is_binary(key) do
    segments =
      key
      |> to_string()
      |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1_\\2")
      |> String.downcase()
      |> String.split(["_", "-", "."], trim: true)

    joined = Enum.join(segments, "_")

    Enum.any?(@credential_compounds, &String.contains?(joined, &1)) or
      (List.last(segments) not in @counter_suffixes and
         Enum.any?(segments, &(&1 in @credential_segments)))
  end

  def sensitive_key?(_key), do: false

  @doc """
  Recursively replaces credential-shaped values with `"[REDACTED]"` for safe
  `Inspect` output.
  """
  @spec redact_for_inspect(term()) :: term()
  def redact_for_inspect(%URI{} = uri), do: scrub_uri(uri, :redact)
  def redact_for_inspect(%MapSet{} = set), do: MapSet.new(set, &redact_for_inspect/1)
  def redact_for_inspect(%Nous.Util.RedactedStruct{} = redacted), do: redacted

  def redact_for_inspect(%mod{} = struct) do
    cond do
      mod in @safe_value_structs ->
        struct

      exports?(mod, :__nous_redacted_inspect__?, 0) and mod.__nous_redacted_inspect__?() ->
        struct

      true ->
        fields =
          for {k, v} <- Map.from_struct(struct), into: %{} do
            if sensitive_key?(k), do: {k, "[REDACTED]"}, else: {k, redact_for_inspect(v)}
          end

        if Inspect.impl_for(struct) == Inspect.Any do
          Map.merge(struct, fields)
        else
          %Nous.Util.RedactedStruct{module: mod, fields: fields}
        end
    end
  end

  def redact_for_inspect(map) when is_map(map) do
    Map.new(map, fn {k, v} ->
      if sensitive_key?(k), do: {k, "[REDACTED]"}, else: {k, redact_for_inspect(v)}
    end)
  end

  def redact_for_inspect(list) when is_list(list), do: redact_list(list)

  def redact_for_inspect(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.map(&redact_for_inspect/1) |> List.to_tuple()
  end

  def redact_for_inspect(other), do: other

  defp redact_list([{k, v} | rest]) when is_atom(k) or is_binary(k) do
    entry = if sensitive_key?(k), do: {k, "[REDACTED]"}, else: {k, redact_for_inspect(v)}
    [entry | redact_list(rest)]
  end

  defp redact_list([head | rest]), do: [redact_for_inspect(head) | redact_list(rest)]
  defp redact_list([]), do: []
  defp redact_list(tail), do: redact_for_inspect(tail)

  @doc """
  Scrubs credentials from a `%URI{}` (`userinfo` and credential-shaped query
  parameters).

  Mode `:redact` replaces secret values with `"[REDACTED]"` for `Inspect`;
  mode `:drop` removes `userinfo` and secret query parameters for persistence.
  """
  @spec scrub_uri(URI.t(), :redact | :drop) :: URI.t()
  def scrub_uri(%URI{} = uri, mode \\ :redact) when mode in [:redact, :drop] do
    userinfo =
      case {uri.userinfo, mode} do
        {nil, _} -> nil
        {_, :redact} -> "[REDACTED]"
        {_, :drop} -> nil
      end

    authority = scrub_uri_authority(uri.authority, mode)
    query = scrub_uri_query(uri.query, mode)
    %URI{uri | userinfo: userinfo, authority: authority, query: query}
  end

  defp scrub_uri_authority(nil, _mode), do: nil

  defp scrub_uri_authority(authority, mode) when is_binary(authority) do
    case :binary.matches(authority, "@") do
      [] ->
        authority

      matches ->
        {pos, 1} = List.last(matches)
        hostport = binary_part(authority, pos + 1, byte_size(authority) - pos - 1)
        if mode == :redact, do: "[REDACTED]@" <> hostport, else: hostport
    end
  end

  defp scrub_uri_query(nil, _mode), do: nil
  defp scrub_uri_query("", _mode), do: ""

  defp scrub_uri_query(query, :redact) when is_binary(query) do
    query
    |> String.split("&")
    |> Enum.map_join("&", fn part ->
      case String.split(part, "=", parts: 2) do
        [raw_key, _val] ->
          if sensitive_key?(safe_decode_www_form(raw_key)),
            do: raw_key <> "=[REDACTED]",
            else: part

        [raw_key] ->
          if sensitive_key?(safe_decode_www_form(raw_key)), do: "[REDACTED]", else: part
      end
    end)
  end

  defp scrub_uri_query(query, :drop) when is_binary(query) do
    kept =
      query
      |> String.split("&")
      |> Enum.reject(fn part ->
        raw_key = part |> String.split("=", parts: 2) |> hd()
        sensitive_key?(safe_decode_www_form(raw_key))
      end)

    case kept do
      [] -> nil
      parts -> Enum.join(parts, "&")
    end
  end

  defp safe_decode_www_form(str) do
    URI.decode_www_form(str)
  rescue
    ArgumentError -> str
  end

  @doc """
  Redacts non-owner fields of a `Nous.RunContext` principal map for `Inspect`,
  preserving `:tenant_id` and `:user_id` while masking tokens, claims, and PII.
  """
  @spec redact_principal(term()) :: term()
  def redact_principal(nil), do: nil

  def redact_principal(principal) when is_map(principal) and not is_struct(principal) do
    Map.new(principal, fn {k, v} ->
      if k in @principal_safe_keys, do: {k, v}, else: {k, "[REDACTED]"}
    end)
  end

  def redact_principal(_other), do: "[REDACTED]"
end
