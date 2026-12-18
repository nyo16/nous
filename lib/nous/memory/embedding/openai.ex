defmodule Nous.Memory.Embedding.OpenAI do
  @moduledoc """
  OpenAI embedding provider.

  Uses text-embedding-3-small by default. Configurable model and base_url.

  ## Options

    * `:api_key` - Required for custom hosts. For `https://api.openai.com`,
      defaults to the configured OpenAI key or `OPENAI_API_KEY`.
    * `:model` - Model name (default: "text-embedding-3-small")
    * `:base_url` - API base URL (default: "https://api.openai.com/v1")
  """

  @behaviour Nous.Memory.Embedding

  @default_model "text-embedding-3-small"
  @default_base_url "https://api.openai.com/v1"
  @default_dimension 1536

  @impl true
  def embed(text, opts \\ []) do
    case post_embeddings(text, opts) do
      {:ok, %Req.Response{status: 200, body: %{"data" => [%{"embedding" => embedding} | _]}}} ->
        {:ok, embedding}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, %{status: status, body: body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def embed_batch(texts, opts \\ []) do
    case post_embeddings(texts, opts) do
      {:ok, %Req.Response{status: 200, body: %{"data" => data}}} ->
        {:ok, data |> Enum.sort_by(& &1["index"]) |> Enum.map(& &1["embedding"])}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, %{status: status, body: body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp post_embeddings(input, opts) do
    base_url = opts[:base_url] || @default_base_url
    api_key = Nous.Providers.OpenAI.api_key(base_url: base_url, api_key: opts[:api_key])

    if api_key do
      Nous.HTTP.Backend.Req.post_json("#{base_url}/embeddings",
        json: %{input: input, model: opts[:model] || @default_model},
        headers: [{"authorization", "Bearer #{api_key}"}, {"content-type", "application/json"}]
      )
    else
      {:error, "OpenAI API key required. Set :api_key explicitly for custom endpoints."}
    end
  end

  @impl true
  def dimension, do: @default_dimension
end
