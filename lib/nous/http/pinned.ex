defmodule Nous.HTTP.Pinned do
  @moduledoc """
  Single-hop download transport shared by web tools and dataset adapters.

  Pass the IP returned by `Nous.UrlGuard.validate_pinned/2` for this URI.
  The hostname remains the TLS identity. The caller must validate every
  redirect independently and supply a body limit in `:max_bytes`.
  """

  alias Mint.HTTP1

  # One passive socket per hop. The address controls the TCP destination;
  # Mint uses the original hostname for Host (including non-default ports),
  # SNI and certificate verification. No pool is keyed on untrusted input.
  @spec get(URI.t(), :inet.ip_address() | nil, [{String.t(), String.t()}], keyword()) ::
          {:ok, %{status: integer(), headers: list(), body: binary()}} | {:error, term()}
  def get(%URI{} = uri, pin, headers, opts) do
    max_bytes = Keyword.fetch!(opts, :max_bytes)
    timeout = Keyword.get(opts, :receive_timeout, 15_000)

    with {:ok, address} <- destination(uri, pin, opts),
         {:ok, conn} <- connect(uri, address, opts) do
      try do
        case HTTP1.request(conn, "GET", target(uri), headers, nil) do
          {:ok, conn, _ref} ->
            read(conn, %{status: nil, headers: nil, chunks: [], size: 0}, max_bytes, timeout)

          {:error, _conn, reason} ->
            {:error, reason}
        end
      after
        HTTP1.close(conn)
      end
    end
  end

  defp destination(_uri, ip, _opts) when is_tuple(ip), do: {:ok, ip}

  defp destination(uri, nil, opts) do
    if opts[:allow_private_hosts] == true,
      do: {:ok, uri.host},
      else: {:error, :missing_pin}
  end

  defp connect(uri, address, opts) do
    timeout = Keyword.get(opts, :connect_timeout, 10_000)

    # Mint uses system roots with a CAStore fallback unless a private CA
    # list is supplied. A one-shot connection never needs a TLS session cache.
    {scheme, transport} =
      case uri.scheme do
        "http" ->
          {:http, [timeout: timeout]}

        "https" ->
          tls = [timeout: timeout, verify: :verify_peer, reuse_sessions: false]
          {:https, tls ++ Keyword.take(opts, [:cacerts])}
      end

    HTTP1.connect(scheme, address, uri.port,
      hostname: uri.host,
      mode: :passive,
      transport_opts: transport
    )
  end

  defp target(uri) do
    path = if uri.path in [nil, ""], do: "/", else: uri.path
    if uri.query, do: path <> "?" <> uri.query, else: path
  end

  defp read(conn, response, limit, timeout) do
    case HTTP1.recv(conn, 0, timeout) do
      {:ok, conn, events} ->
        case Enum.reduce_while(events, response, &consume(&1, &2, limit)) do
          {:ok, _} = result -> result
          {:error, _} = error -> error
          response -> read(conn, response, limit, timeout)
        end

      {:error, _conn, reason, _events} ->
        {:error, reason}
    end
  end

  defp consume({:status, _, status}, response, _limit),
    do: {:cont, %{response | status: status, headers: nil}}

  # Trailers must not override the original Content-Type or Location.
  defp consume({:headers, _, headers}, response, _limit),
    do: {:cont, %{response | headers: response.headers || headers}}

  defp consume({:data, _, chunk}, response, limit) do
    size = response.size + byte_size(chunk)

    if size > limit do
      {:halt, {:error, {:too_large, limit}}}
    else
      {:cont, %{response | size: size, chunks: [chunk | response.chunks]}}
    end
  end

  defp consume({:done, _}, response, _limit) do
    body = response.chunks |> Enum.reverse() |> IO.iodata_to_binary()
    {:halt, {:ok, %{status: response.status, headers: response.headers, body: body}}}
  end
end
