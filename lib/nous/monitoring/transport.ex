defmodule Nous.Monitoring.Transport do
  @moduledoc false

  alias Nous.HTTP.Pinned

  @connect_timeout 500
  @response_timeout 1500
  @max_response 65_536

  def new!(opts) do
    key = opts[:api_key]

    unless is_binary(key) and byte_size(key) >= 32 and key =~ ~r/\A[!-~]+\z/ and
             key != opts[:session_key] do
      raise ArgumentError, "expected a distinct :api_key of at least 32 visible ASCII bytes"
    end

    origin = origin!(opts[:endpoint])
    %{origin: origin, pin: pin(origin), auth: fn -> {:bearer, key} end}
  end

  defp origin!(endpoint) do
    with true <- is_binary(endpoint),
         {:ok,
          %URI{
            scheme: scheme,
            host: host,
            port: port,
            path: path,
            userinfo: nil,
            query: nil,
            fragment: nil
          } = uri} <- URI.new(endpoint),
         true <- is_binary(host) and host != "" and port in 1..65_535 and path in [nil, "", "/"],
         true <- scheme == "https" or (scheme == "http" and loopback?(host)) do
      uri
    else
      _ -> raise ArgumentError, "expected an HTTPS origin (HTTP only for loopback)"
    end
  end

  defp loopback?("localhost"), do: true
  defp loopback?("::1"), do: true

  defp loopback?(host),
    do: match?({:ok, {127, _, _, _}}, :inet.parse_strict_address(String.to_charlist(host)))

  # Finch publishes the full request, including Authorization and the body,
  # to its telemetry handlers. Use Req's encoding and auth steps directly on
  # a private Mint connection instead. No global plugins, redirects or retries.
  def deliver(%{origin: uri, auth: auth, pin: pin}, method, payload) do
    path = if method == :post, do: "/api/telemetry", else: "/api/telemetry/capture"

    request =
      Req.Request.new(
        method: method,
        url: %{uri | path: path},
        options: [auth: auth, json: payload]
      )
      |> Req.Steps.auth()
      |> Req.Steps.encode_body()

    case Pinned.upload(request, pin,
           allow_private_hosts: uri.scheme == "https",
           connect_timeout: @connect_timeout,
           send_timeout: @connect_timeout,
           send_timeout_close: true,
           receive_timeout: @response_timeout,
           max_bytes: @max_response
         ) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      _ -> :error
    end
  rescue
    # TLS setup can raise when the host has no usable CA store. Never log
    # request arguments, an exception containing headers or a response body.
    _error in [ArgumentError, RuntimeError, ErlangError, Jason.EncodeError] -> :error
  catch
    :exit, _reason -> :error
  end

  # Never entrust a cleartext bearer to a resolver's idea of localhost.
  defp pin(%URI{scheme: "https"}), do: nil
  defp pin(%URI{host: "localhost"}), do: {127, 0, 0, 1}

  defp pin(%URI{host: host}) do
    {:ok, address} = :inet.parse_strict_address(String.to_charlist(host))
    address
  end
end
