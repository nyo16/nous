defmodule Nous.Monitoring.Transport do
  @moduledoc false

  alias Nous.HTTP.Pinned

  @connect_timeout 500
  @response_timeout 1500
  @max_response 65_536

  @reserved_headers ~w(
    accept accept-encoding connection content-encoding content-length content-type cookie
    expect forwarded host http2-settings keep-alive proxy-authenticate proxy-authorization
    proxy-connection te trailer transfer-encoding upgrade user-agent via x-http-method-override
    x-original-url x-rewrite-url
  )

  def new!(opts) do
    backend = Keyword.get(opts, :backend, :nous_ui)
    uri = endpoint!(opts[:endpoint], backend, opts[:session_key])
    headers = headers!(backend, opts)

    # The URL and custom headers can both contain secrets. Keep the entire
    # template opaque in worker state and OTP status reports.
    request = Req.Request.new(method: :post, url: uri, headers: headers)
    %{backend: backend, pin: pin(uri), request: fn -> request end}
  end

  defp headers!(:nous_ui, opts) do
    key = opts[:api_key]

    unless visible?(key) and byte_size(key) >= 32 and key != opts[:session_key] do
      raise ArgumentError, "expected a distinct :api_key of at least 32 visible ASCII bytes"
    end

    [{"authorization", "Bearer " <> key}]
  end

  defp headers!(:langfuse, opts) do
    key = opts[:secret_key]
    project = opts[:project_id]

    unless visible?(key) and visible?(project) and key != project and
             opts[:session_key] not in [key, project] do
      raise ArgumentError, "expected distinct, visible ASCII :secret_key and :project_id"
    end

    [
      {"authorization", "Bearer " <> key},
      {"langfuse-project-id", project},
      {"x-langfuse-ingestion-version", "4"}
    ]
  end

  defp headers!(:otlp, opts) do
    custom_headers!(Keyword.get(opts, :headers, []), opts[:session_key], %{})
  end

  defp visible?(value), do: is_binary(value) and value =~ ~r/\A[!-~]+\z/

  defp custom_headers!([], _session_key, headers), do: headers

  defp custom_headers!([{name, value} | rest], session_key, headers)
       when is_binary(name) and is_binary(value) do
    # Avoid field-name aliases in intermediaries that translate '_' to '-'.
    field = String.downcase(name, :ascii)

    unless field =~ ~r/\A[a-z0-9][a-z0-9-]*\z/ and value =~ ~r/\A[!-~]+(?: +[!-~]+)*\z/ and
             field not in @reserved_headers and not String.starts_with?(field, "x-forwarded-") and
             not Map.has_key?(headers, field) and not contains_key?(name, session_key) and
             not contains_key?(value, session_key) do
      raise ArgumentError, "expected safe, unique OTLP :headers independent of :session_key"
    end

    custom_headers!(rest, session_key, Map.put(headers, field, value))
  end

  defp custom_headers!(_, _, _),
    do: raise(ArgumentError, "expected OTLP :headers to be a list of string pairs")

  defp contains_key?(text, key), do: is_binary(key) and String.contains?(text, key)

  defp endpoint!(endpoint, backend, session_key) do
    with true <- visible?(endpoint) and not contains_key?(endpoint, session_key),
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
         true <- is_binary(host) and host != "" and port in 1..65_535,
         true <- scheme == "https" or (scheme == "http" and loopback?(host)),
         true <- backend == :otlp or path in [nil, "", "/"] do
      %{uri | path: trace_path(backend, path)}
    else
      _ -> raise ArgumentError, "expected an HTTPS monitoring endpoint (HTTP only for loopback)"
    end
  end

  defp trace_path(:nous_ui, _), do: "/api/telemetry"
  defp trace_path(:langfuse, _), do: "/api/public/otel/v1/traces"
  defp trace_path(:otlp, path) when path in [nil, "", "/"], do: "/v1/traces"
  defp trace_path(:otlp, path), do: path
  defp trace_path(_, _), do: raise(ArgumentError, "unknown monitoring backend")

  defp loopback?("localhost"), do: true
  defp loopback?("::1"), do: true

  defp loopback?(host),
    do: match?({:ok, {127, _, _, _}}, :inet.parse_strict_address(String.to_charlist(host)))

  # Finch publishes the full request, including Authorization and the body,
  # to its telemetry handlers. Use Req's encoder on a private Mint connection
  # instead. No global plugins, redirects or retries.
  def deliver(%{backend: backend}, :put, _) when backend != :nous_ui, do: :error

  def deliver(%{backend: backend, request: template, pin: pin}, method, payload) do
    request = template.()

    request =
      case method do
        :post -> request
        :put -> %{request | method: :put, url: %{request.url | path: "/api/telemetry/capture"}}
      end

    request = Req.Steps.encode_body(%{request | options: %{json: payload}})

    case Pinned.upload(request, pin,
           allow_private_hosts: request.url.scheme == "https",
           buffer_response: backend != :nous_ui,
           connect_timeout: @connect_timeout,
           send_timeout: @connect_timeout,
           send_timeout_close: true,
           receive_timeout: @response_timeout,
           max_bytes: @max_response
         ) do
      {:ok, %{status: status}} when backend == :nous_ui and status in 200..299 -> :ok
      {:ok, %{status: 200, body: body}} -> otlp_result(body)
      _ -> :error
    end
  rescue
    # TLS setup can raise when the host has no usable CA store. Never log
    # request arguments, an exception containing headers or a response body.
    _error in [ArgumentError, RuntimeError, ErlangError] -> :error
    _error in [Jason.EncodeError, Protocol.UndefinedError] -> :error
  catch
    :exit, _reason -> :error
  end

  # OTLP reports rejections inside a 200 response. A warning can also set
  # partialSuccess without rejecting spans; protobuf JSON omits default zeros.
  defp otlp_result(body) do
    with {:ok, %{} = response} <- Jason.decode(body),
         %{} = partial <- Map.get(response, "partialSuccess", %{}),
         true <- Map.get(partial, "rejectedSpans", 0) in [0, "0"] do
      :ok
    else
      _ -> :error
    end
  end

  # Never entrust a cleartext bearer to a resolver's idea of localhost.
  defp pin(%URI{scheme: "https"}), do: nil
  defp pin(%URI{host: "localhost"}), do: {127, 0, 0, 1}

  defp pin(%URI{host: host}) do
    {:ok, address} = :inet.parse_strict_address(String.to_charlist(host))
    address
  end
end
