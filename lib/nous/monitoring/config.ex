defmodule Nous.Monitoring.Config do
  @moduledoc false

  alias Nous.Monitoring.{Event, Transport}

  @common [:endpoint, :session_key, :max_pending]
  @options %{
    nous_ui: [:api_key, :capture_content],
    langfuse: [:secret_key, :project_id],
    otlp: [:headers]
  }

  # Validate every destination before attaching any handlers. Only opaque
  # encoders and transports enter child specs, never raw credentials.
  def destinations!(opts) do
    if Keyword.has_key?(opts, :destinations) do
      validate_keys!(opts, [:enabled, :destinations])
      destinations = opts[:destinations]
      validate_keys!(destinations, Map.keys(@options))

      if destinations == [] do
        raise ArgumentError, "expected at least one monitoring destination"
      end

      Enum.map(destinations, fn {backend, settings} -> destination!(backend, settings) end)
    else
      backend = Keyword.get(opts, :backend, :nous_ui)
      [destination!(backend, opts, [:enabled, :backend])]
    end
  end

  defp options!(backend) do
    case Map.fetch(@options, backend) do
      {:ok, options} -> options ++ @common
      :error -> raise ArgumentError, "expected monitoring backend :nous_ui, :langfuse or :otlp"
    end
  end

  defp validate_keys!(opts, allowed) do
    unless Keyword.keyword?(opts) and Keyword.keys(opts) -- allowed == [] do
      raise ArgumentError,
            "unexpected or duplicate monitoring options; allowed: #{inspect(allowed)}"
    end
  end

  defp destination!(backend, opts, extra \\ []) do
    validate_keys!(opts, extra ++ options!(backend))
    limit = Keyword.get(opts, :max_pending, 256)
    automatic = Keyword.get(opts, :capture_content, false)

    unless is_integer(limit) and limit in 1..65_536 and is_boolean(automatic) do
      raise ArgumentError, "expected :max_pending in 1..65536 and boolean :capture_content"
    end

    %{
      backend: backend,
      limit: limit,
      automatic: automatic,
      encoder: Event.session_encoder(opts[:session_key]),
      transport: Transport.new!(Keyword.put(opts, :backend, backend))
    }
  end
end
