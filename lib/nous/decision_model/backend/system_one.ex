defmodule Nous.DecisionModel.Backend.SystemOne do
  @moduledoc """
  HTTP backend for the TypeSafe-compatible **System One** API
  (`POST /v1/systemone`), plus a Cloudflare **Workers AI** preset.

  Servers: vLLM, SGLang (Clef), llama-server, Jev / OpenRouter, LiteLLM.

      # Self-hosted (vLLM, SGLang, llama-server)
      Nous.DecisionModel.parse("systemone:Cloudflare/clef-flash", base_url: "http://localhost:8000")

      # Cloudflare Workers AI (reads CLOUDFLARE_ACCOUNT_ID / CLOUDFLARE_API_TOKEN)
      Nous.DecisionModel.parse("workers_ai:clef-flash")

  ## Wire format

  Request (key order is kept: questions and options are sent in the order
  declared, never re-sorted):

      {"model": "clef-flash",
       "state": ...,
       "questions": {"<id>": {"type": "noul", "instructions": "...",
                              "criteria": {"true": "...", "false": "..."}}}}

  No top-level `instructions` is ever sent: Clef-on-vLLM and Decision 3.0
  answer it with HTTP 400. Answers come back keyed by question id; Workers AI
  wraps them in its `{"result": ..., "success": true}` envelope, which is
  unwrapped.

  ## Options

    * `:base_url` - server root, e.g. `"http://localhost:8000"` (a trailing
      `/v1` is accepted). Required unless `preset: :workers_ai`, where it
      defaults to `"https://api.cloudflare.com/client/v4"`.
    * `:preset` - `:workers_ai` for Cloudflare Workers AI.
    * `:api_key` - bearer token. Workers AI default: `CLOUDFLARE_API_TOKEN`.
    * `:account_id` - Workers AI account. Default: `CLOUDFLARE_ACCOUNT_ID`.
    * `:timeout` - request timeout in ms. Default `5_000` (decisions are
      short; HTTP's 180 s default would stall a guard).
    * `:allow_private_hosts` - allow a private-network `base_url`. Loopback
      URLs (`localhost`, `127.0.0.1`, `::1`) are always allowed; any other URL
      goes through `Nous.UrlGuard`'s SSRF checks.
    * `:max_state_tokens` - token budget for state plus questions. Default
      24,576 for Workers AI Clef-Flash, 64,000 for Clef-Omni, 65,536 for
      Clef and Clef 2, 16,384 for self-hosted servers and unknown models.
      This is a planning budget, not a guarantee of input coverage.
      `estimate_input/3` can flag a possible truncation before a direct call.
    * `:http_backend` - a `Nous.HTTP.Backend` module for this backend's
      requests.

  ## Errors

    * 429 → `reason: :http`, `retryable?: true`, `retry_after_ms` from
      `Nous.Errors.RetryInfo`
    * 400 / 413 whose body says the request is too long → `:oversize`
    * other 4xx → `:http`; 5xx → `:http`, `retryable?: true`
    * transport timeout → `:timeout`; connection failures → `:unavailable`
    * a response with an undeclared id, option or level → `:unknown_label`

  vLLM's logprob-read models are batch-nondeterministic unless the server
  runs with `VLLM_BATCH_INVARIANT=1`; set it for security use.
  """

  @behaviour Nous.DecisionModel.Backend

  alias Nous.DecisionModel
  alias Nous.DecisionModel.{Backend, Defang, OrderedObject, Question, Result, SystemOneWire}
  alias Nous.DecisionModel.Backend.HTTP, as: DecisionHTTP

  @workers_ai_base_url "https://api.cloudflare.com/client/v4"
  @path_segment ~r/\A[A-Za-z0-9._\-]+\z/
  @workers_windows %{
    "clef" => 65_536,
    "clef-2" => 65_536,
    "clef-flash" => 24_576,
    "clef-omni" => 64_000
  }
  @default_window 16_384

  @impl true
  def decide(%DecisionModel{opts: opts} = dm, state, questions, call_opts) do
    with :ok <- check_count(dm, questions),
         {:ok, url, headers} <- endpoint(dm),
         {:ok, response} <-
           DecisionHTTP.post(
             __MODULE__,
             url,
             body(dm, state, questions),
             headers,
             opts,
             call_opts
           ),
         {:ok, payload} <- unwrap(response),
         {:ok, answers} <- SystemOneWire.decode_answers(payload["answers"], questions, __MODULE__) do
      {:ok,
       %Result{
         answers: answers,
         usage: SystemOneWire.usage(payload["usage"]),
         served_model: SystemOneWire.served_model(payload),
         backend: __MODULE__,
         model: dm.model
       }}
    end
  end

  @impl true
  def max_state_tokens(%DecisionModel{opts: opts, model: model}) do
    if opts[:preset] == :workers_ai,
      do: Map.get(@workers_windows, model, @default_window),
      else: @default_window
  end

  @doc """
  Compare the defanged request size in bytes to the planning window.
  Includes questions and JSON framing. This is a one-token-per-byte
  estimate, not the server's tokenizer or a guarantee about its template.
  Direct calls reject known excessive question counts, not byte estimates.
  """
  @spec estimate_input(DecisionModel.t(), term(), Question.input()) ::
          {:ok, map()} | {:error, Nous.Errors.DecisionModelError.t()}
  def estimate_input(%DecisionModel{backend: __MODULE__} = dm, state, questions) do
    questions = Question.normalize!(questions)

    with :ok <- check_count(dm, questions) do
      bytes =
        body(dm, Defang.defang_term(state), questions)
        |> JSON.encode_to_iodata!()
        |> IO.iodata_length()

      window = DecisionModel.max_state_tokens(dm)
      status = if bytes > window, do: :possible_truncation, else: :estimated_fit
      {:ok, %{status: status, estimated_tokens: bytes, window: window}}
    end
  end

  defp check_count(%{model: model, opts: opts}, questions) do
    if opts[:preset] == :workers_ai and is_map_key(@workers_windows, model) and
         length(questions) > 64 do
      {:error,
       Backend.error(__MODULE__, :oversize, "Workers AI #{model} accepts at most 64 questions")}
    else
      :ok
    end
  end

  defp body(dm, state, questions) do
    OrderedObject.new(
      maybe_model(dm.model) ++
        [{"state", state}, {"questions", SystemOneWire.encode_questions(questions)}]
    )
  end

  defp maybe_model(nil), do: []
  defp maybe_model(model), do: [{"model", model}]

  defp endpoint(%DecisionModel{opts: opts} = dm) do
    case Keyword.get(opts, :preset) do
      :workers_ai -> workers_ai_endpoint(dm)
      nil -> systemone_endpoint(opts)
      other -> {:error, config_error("unknown SystemOne preset #{inspect(other)}")}
    end
  end

  defp systemone_endpoint(opts) do
    case Keyword.get(opts, :base_url) do
      base when is_binary(base) and base != "" ->
        {:ok, DecisionHTTP.root(base) <> "/v1/systemone", auth_headers(opts[:api_key])}

      _ ->
        {:error, config_error("systemone decision models require :base_url")}
    end
  end

  defp workers_ai_endpoint(%DecisionModel{model: model, opts: opts}) do
    account = Keyword.get(opts, :account_id) || System.get_env("CLOUDFLARE_ACCOUNT_ID")
    token = Keyword.get(opts, :api_key) || System.get_env("CLOUDFLARE_API_TOKEN")
    base = Keyword.get(opts, :base_url, @workers_ai_base_url)

    cond do
      not path_segment?(account) ->
        {:error, config_error("Workers AI needs CLOUDFLARE_ACCOUNT_ID (or :account_id)")}

      not (is_binary(token) and token != "") ->
        {:error, config_error("Workers AI needs CLOUDFLARE_API_TOKEN (or :api_key)")}

      not path_segment?(model) ->
        {:error, config_error("invalid Workers AI model #{inspect(model)}")}

      true ->
        url =
          String.trim_trailing(base, "/") <>
            "/accounts/#{account}/ai/run/@cf/cloudflare/#{model}"

        {:ok, url, auth_headers(token)}
    end
  end

  defp path_segment?(value), do: is_binary(value) and Regex.match?(@path_segment, value)

  defp auth_headers(token) when is_binary(token) and token != "",
    do: [{"authorization", "Bearer " <> token}]

  defp auth_headers(_), do: []

  # Workers AI REST responses: {"result": {...}, "success": true, ...}.
  defp unwrap(%{"result" => %{} = result}), do: {:ok, result}
  defp unwrap(%{"answers" => _} = payload), do: {:ok, payload}

  defp unwrap(other) do
    {:error,
     Backend.error(__MODULE__, :invalid_response, "no answers in response: #{inspect(other)}")}
  end

  defp config_error(message), do: Backend.error(__MODULE__, :unavailable, message)
end
