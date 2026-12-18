defmodule Nous.HTTP.Backend.Req do
  @moduledoc """
  `Nous.HTTP.Backend` implementation backed by `Req` (which uses `Finch`
  under the hood).

  The default backend — picks up the existing `Req`/`Finch` pool that is
  already in the dependency tree, supports redirects, retries, and the
  rest of the Req middleware chain. See `Nous.HTTP.Backend` for how to
  switch to the hackney backend.
  """

  @behaviour Nous.HTTP.Backend

  require Logger

  # 3 minutes — LLMs with reasoning/long completions routinely exceed
  # the previous 60s default. Per-call `:timeout` opt overrides.
  @default_timeout 180_000

  @impl Nous.HTTP.Backend
  def post(url, body, headers, opts \\ [])
      when is_binary(url) and is_map(body) and is_list(headers) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    finch_name = Keyword.get(opts, :finch_name) || Application.get_env(:nous, :finch, Nous.Finch)

    # Note: Req disallows both `:finch` and `:connect_options` — connect
    # timeouts are pool-level when using a named Finch pool. If callers
    # need a custom connect timeout, configure it on the Finch pool
    # itself (`Nous.Application` starts `Nous.Finch`).
    # redirect: false — LLM provider APIs never legitimately 3xx, and Req's
    # default follow (max_redirects: 10) does NOT re-validate the target, which
    # would let a compromised/MITM'd upstream bounce the request (and any
    # forwarded context) to an internal/metadata address. See UrlGuard.
    case post_json(url,
           json: body,
           headers: headers,
           receive_timeout: timeout,
           finch: [name: finch_name]
         ) do
      {:ok, %Req.Response{status: status, body: response_body}} when status in 200..299 ->
        {:ok, response_body}

      {:ok, %Req.Response{status: status, body: response_body, headers: resp_headers}} ->
        Logger.warning(
          "HTTP request failed with status #{status}: #{Nous.Util.truncate_for_log(response_body)}"
        )

        # Headers are surfaced (Retry-After etc.) so Nous.Errors.RetryInfo
        # can extract server-suggested backoff. Req returns headers as a
        # map of lowercased name => list of values; flatten to a list of
        # {name, value} pairs to match the shape other layers expect.
        {:error, %{status: status, body: response_body, headers: normalize_headers(resp_headers)}}

      # req 0.6 wraps transport failures in its own %Req.TransportError{};
      # earlier versions (and some paths that still bubble Mint errors up
      # unwrapped) surface %Mint.TransportError{}. Match both, otherwise the
      # clause is dead and transport failures fall through to the generic
      # handler below, losing the "Transport error" signal.
      {:error, %mod{reason: reason} = error}
      when mod in [Req.TransportError, Mint.TransportError] ->
        Logger.error("Transport error: #{inspect(reason)}")
        {:error, error}

      {:error, error} ->
        Logger.error("HTTP request error: #{inspect(error)}")
        {:error, error}
    end
  end

  # Keep Req's JSON decoding and response envelope for embedding clients,
  # but stop reading before another chunk can put the body over the cap.
  @doc false
  def post_json(url, opts) do
    limit = Nous.HTTP.Buffer.max_buffer_size()

    into = fn {:data, chunk}, {request, response} ->
      body = response.body

      if byte_size(body) + byte_size(chunk) > limit do
        # Non-binary sentinel: Req must not decode a truncated JSON body.
        {:halt, {request, %{response | body: :body_too_large}}}
      else
        {:cont, {request, %{response | body: body <> chunk}}}
      end
    end

    opts = Keyword.merge(opts, redirect: false, compressed: false, into: into)

    case Req.post(url, opts) do
      {:ok, %Req.Response{body: :body_too_large}} ->
        {:error, %{reason: :body_too_large, max_bytes: limit}}

      result ->
        result
    end
  end

  # Req returns headers as %{"name" => ["value", ...]}. Flatten into the
  # [{name, value}] shape that downstream consumers (RetryInfo) expect.
  defp normalize_headers(headers) when is_map(headers) do
    Enum.flat_map(headers, fn {k, vs} -> Enum.map(vs, &{k, &1}) end)
  end
end
