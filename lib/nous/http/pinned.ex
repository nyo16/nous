defmodule Nous.HTTP.Pinned do
  @moduledoc """
  Single-hop HTTP transport shared by web tools, dataset adapters and monitoring.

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
    request(uri, pin, "GET", headers, nil, opts)
  end

  @doc false
  # Uploads discard the reply unless the protocol needs an acknowledgement
  # body. Both modes enforce the same byte limit and absolute read deadline.
  def upload(%Req.Request{method: method} = req, pin, opts) when method in [:post, :put] do
    verb = if method == :post, do: "POST", else: "PUT"
    request(req.url, pin, verb, Req.get_headers_list(req), req.body, opts)
  end

  defp request(uri, pin, method, headers, body, opts) do
    max_bytes = Keyword.fetch!(opts, :max_bytes)
    timeout = Keyword.get(opts, :receive_timeout, 15_000)

    with {:ok, address} <- destination(uri, pin, opts),
         {:ok, conn} <- connect(uri, address, opts) do
      try do
        case HTTP1.request(conn, method, target(uri), headers, body) do
          {:ok, conn, _ref} ->
            if method == "GET" do
              read(conn, %{status: nil, headers: nil, chunks: [], size: 0}, max_bytes, timeout)
            else
              deadline = System.monotonic_time(:millisecond) + timeout
              chunks = if opts[:buffer_response], do: []

              read(
                conn,
                %{status: nil, headers: nil, chunks: chunks, size: 0},
                max_bytes,
                {:until, deadline}
              )
            end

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
      transport_opts: transport ++ Keyword.take(opts, [:send_timeout, :send_timeout_close])
    )
  end

  defp target(uri) do
    path = if uri.path in [nil, ""], do: "/", else: uri.path
    if uri.query, do: path <> "?" <> uri.query, else: path
  end

  defp read(conn, response, limit, timeout) do
    case recv(conn, timeout) do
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

  defp recv(conn, {:until, deadline}) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining > 0, do: HTTP1.recv(conn, 0, remaining), else: {:error, conn, :timeout, []}
  end

  defp recv(conn, timeout), do: HTTP1.recv(conn, 0, timeout)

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
      chunks = if response.chunks, do: [chunk | response.chunks]
      {:cont, %{response | size: size, chunks: chunks}}
    end
  end

  defp consume({:done, _}, %{chunks: nil, status: status}, _limit),
    do: {:halt, {:ok, %{status: status}}}

  defp consume({:done, _}, response, _limit) do
    body = response.chunks |> Enum.reverse() |> IO.iodata_to_binary()
    {:halt, {:ok, %{status: response.status, headers: response.headers, body: body}}}
  end
end
