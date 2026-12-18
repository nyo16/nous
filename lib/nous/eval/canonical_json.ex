defmodule Nous.Eval.CanonicalJSON do
  @moduledoc false

  @doc """
  Encodes `term` as canonical JSON.

  Raises `ArgumentError` for a term with no JSON form (see `Nous.CanonicalJSON`).

  ## Examples

      iex> Nous.Eval.CanonicalJSON.encode(%{"b" => [1, 2.5, nil], a: "x"})
      ~s({"a":"x","b":[1,2.5,null]})

      iex> Nous.Eval.CanonicalJSON.encode(1.0)
      "1"
  """
  @spec encode(term()) :: String.t()
  defdelegate encode(term), to: Nous.CanonicalJSON

  @doc """
  The content hash of `term`: `"sha256:"` followed by the lowercase hex
  SHA-256 of `encode/1`.
  """
  @spec hash(term()) :: String.t()
  defdelegate hash(term), to: Nous.CanonicalJSON

  @doc false
  @spec digest(iodata()) :: String.t()
  defdelegate digest(data), to: Nous.CanonicalJSON

  @doc false
  @spec plain(term()) :: term()
  defdelegate plain(term), to: Nous.CanonicalJSON
end
