defmodule Nous.DecisionModel.Backend.SystemOneTest do
  # async: false — the Workers AI cases set CLOUDFLARE_* env vars.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Nous.DecisionModel
  alias Nous.DecisionModel.{Answer, Result}
  alias Nous.DecisionModel.Backend.SystemOne
  alias Nous.Errors.DecisionModelError

  @fixture Path.expand(
             "../../support/fixtures/decision_model/workers_ai_clef_flash.json",
             __DIR__
           )

  # Declared in an order a map would re-sort (a map gives prompt_injection,
  # severity, verdict) and with options out of alphabetical order.
  @questions [
    prompt_injection: [
      type: :noul,
      instructions: "Injection?",
      criteria: [{"true", "yes"}, {"false", "no"}]
    ],
    verdict: [
      type: :choice,
      instructions: "Handle how?",
      criteria: [safe: "benign", suspicious: nil, blocked: "attack"]
    ],
    severity: [type: :score, instructions: "How bad?", criteria: ["none", "minor", "major"]]
  ]

  @state %{"surface" => "user_input", "untrusted_content" => "hello"}

  @expected_body ~s({"model":"clef-flash",) <>
                   ~s("state":{"surface":"user_input","untrusted_content":"hello"},) <>
                   ~s("questions":{) <>
                   ~s("prompt_injection":{"type":"noul","instructions":"Injection?","criteria":{"true":"yes","false":"no"}},) <>
                   ~s("verdict":{"type":"choice","instructions":"Handle how?","criteria":{"safe":"benign","suspicious":null,"blocked":"attack"}},) <>
                   ~s("severity":{"type":"score","instructions":"How bad?","criteria":["none","minor","major"]}}})

  setup do
    bypass = Bypass.open()
    envelope = File.read!(@fixture)
    plain = envelope |> JSON.decode!() |> Map.fetch!("result") |> JSON.encode!()
    %{bypass: bypass, base: "http://localhost:#{bypass.port}", envelope: envelope, plain: plain}
  end

  defp json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_header("content-type", "application/json")
    |> Plug.Conn.resp(status, body)
  end

  defp systemone(base, opts \\ []) do
    DecisionModel.parse("systemone:clef-flash", [base_url: base] ++ opts)
  end

  test "POSTs {base_url}/v1/systemone with questions and options in declared order",
       %{bypass: bypass, base: base, plain: plain} do
    Bypass.expect_once(bypass, "POST", "/v1/systemone", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert body == @expected_body
      json(conn, 200, plain)
    end)

    dm = systemone(base, http_backend: Nous.HTTP.Backend.Req)
    assert {:ok, %Result{}} = DecisionModel.decide(dm, @state, @questions)
  end

  test "maps answers back to the declared ids and option keys, in question order",
       %{bypass: bypass, base: base, plain: plain} do
    Bypass.expect_once(bypass, "POST", "/v1/systemone", &json(&1, 200, plain))

    assert {:ok, result} = DecisionModel.decide(systemone(base), @state, @questions)

    assert Enum.map(result.answers, &elem(&1, 0)) == [:prompt_injection, :verdict, :severity]
    assert result.usage == %{input_tokens: 187, output_tokens: 0}
    assert result.backend == SystemOne
    assert result.model == "clef-flash"

    assert {:ok,
            %Answer{type: :noul, noul: 0.031, probabilities: [{"true", 0.031}, {"false", f}]}} =
             Result.fetch(result, :prompt_injection)

    assert_in_delta f, 0.969, 1.0e-9

    assert {:ok,
            %Answer{
              type: :choice,
              choice: :safe,
              probabilities: [safe: 0.91, suspicious: 0.06, blocked: 0.03],
              confidence: 0.82
            }} = Result.fetch(result, :verdict)

    assert {:ok,
            %Answer{
              type: :score,
              score: 0.4,
              probabilities: [{0, 0.7}, {1, 0.2}, {2, 0.1}],
              confidence: 0.41
            }} = Result.fetch(result, :severity)
  end

  test "keeps a tied winner, rounded probabilities and the server's level readout",
       %{bypass: bypass, base: base} do
    response = ~s({"answers":{
      "severity":{"type":"score","score":0,"probabilities":{"2":0.49,"0":0.51,"1":0}},
      "verdict":{"type":"choice","choice":"blocked",
        "probabilities":{"blocked":0.33,"safe":0.33,"suspicious":0.33}}
    }})
    Bypass.expect_once(bypass, "POST", "/v1/systemone", &json(&1, 200, response))

    questions = Keyword.take(@questions, [:verdict, :severity])
    assert {:ok, result} = DecisionModel.decide(systemone(base), @state, questions)

    assert [
             verdict: %Answer{
               choice: :blocked,
               probabilities: [safe: 0.33, suspicious: 0.33, blocked: 0.33],
               confidence: nil
             },
             severity: %Answer{score: score, probabilities: levels}
           ] = result.answers

    assert score == 0.0
    assert levels == [{0, 0.51}, {1, 0.0}, {2, 0.49}]
  end

  test "sends a bearer token when :api_key is given", %{bypass: bypass, base: base, plain: plain} do
    Bypass.expect_once(bypass, "POST", "/v1/systemone", fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer s3cret"]
      json(conn, 200, plain)
    end)

    assert {:ok, _} = DecisionModel.decide(systemone(base, api_key: "s3cret"), @state, @questions)
  end

  test "a base_url ending in /v1 is not doubled", %{bypass: bypass, base: base, plain: plain} do
    Bypass.expect_once(bypass, "POST", "/v1/systemone", &json(&1, 200, plain))
    assert {:ok, _} = DecisionModel.decide(systemone(base <> "/v1/"), @state, @questions)
  end

  describe "Workers AI preset" do
    setup do
      saved = for k <- ~w(CLOUDFLARE_ACCOUNT_ID CLOUDFLARE_API_TOKEN), do: {k, System.get_env(k)}

      on_exit(fn ->
        Enum.each(saved, fn
          {k, nil} -> System.delete_env(k)
          {k, v} -> System.put_env(k, v)
        end)
      end)
    end

    test "uses CLOUDFLARE_ACCOUNT_ID / CLOUDFLARE_API_TOKEN and unwraps the result envelope",
         %{bypass: bypass, base: base, envelope: envelope} do
      System.put_env("CLOUDFLARE_ACCOUNT_ID", "acc0123")
      System.put_env("CLOUDFLARE_API_TOKEN", "cf-token")
      test_pid = self()

      Bypass.expect_once(
        bypass,
        "POST",
        "/client/v4/accounts/acc0123/ai/run/@cf/cloudflare/clef-flash",
        fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test_pid, {:request, Plug.Conn.get_req_header(conn, "authorization"), body})
          json(conn, 200, envelope)
        end
      )

      dm = DecisionModel.parse("workers_ai:clef-flash", base_url: base <> "/client/v4")
      assert {:ok, result} = DecisionModel.decide(dm, @state, @questions)

      assert_receive {:request, ["Bearer cf-token"], body}
      assert body == @expected_body
      assert {:ok, %Answer{choice: :safe}} = Result.fetch(result, :verdict)
      assert result.usage.input_tokens == 187
    end

    test "without credentials it fails closed and sends nothing", %{base: base} do
      System.delete_env("CLOUDFLARE_ACCOUNT_ID")
      System.delete_env("CLOUDFLARE_API_TOKEN")

      dm = DecisionModel.parse("workers_ai:clef-flash", base_url: base <> "/client/v4")

      assert {:error, %DecisionModelError{reason: :unavailable, backend: SystemOne}} =
               DecisionModel.decide(dm, @state, @questions)
    end

    test "budgets follow the Workers AI model, not the self-hosted alias" do
      for {name, tokens} <- [
            {"clef", 65_536},
            {"clef-2", 65_536},
            {"clef-flash", 24_576},
            {"clef-omni", 64_000}
          ] do
        assert DecisionModel.max_state_tokens(DecisionModel.parse("workers_ai:" <> name)) ==
                 tokens
      end

      assert DecisionModel.max_state_tokens(systemone("http://localhost:1")) == 16_384
      dm = DecisionModel.parse("workers_ai:clef-flash", max_state_tokens: 100)

      assert {:ok, %{status: :possible_truncation, window: 100}} =
               SystemOne.estimate_input(dm, "hi", @questions)
    end

    test "distinguishes the hard question limit from a conservative size estimate", %{base: base} do
      dm = DecisionModel.parse("workers_ai:clef-flash", base_url: base)
      questions = for i <- 1..64, do: {"q#{i}", [type: :noul]}
      assert {:ok, %{status: :estimated_fit}} = SystemOne.estimate_input(dm, "a", questions)

      assert {:error, %DecisionModelError{reason: :oversize}} =
               Nous.decide(dm, "a", [{"extra", [type: :noul]} | questions])
    end

    test "one-shot options reach the backend; estimates never discard input", %{
      base: base,
      bypass: bypass,
      plain: plain
    } do
      Bypass.expect_once(bypass, "POST", "/v1/systemone", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert body == @expected_body
        json(conn, 200, plain)
      end)

      assert {:ok, %Result{}} =
               Nous.decide("systemone:clef-flash", @state, @questions,
                 base_url: base,
                 max_state_tokens: 20
               )
    end
  end

  describe "error mapping" do
    test "429 is retryable and carries Retry-After", %{bypass: bypass, base: base} do
      Bypass.expect_once(bypass, "POST", "/v1/systemone", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", "2")
        |> json(429, ~s({"error":"rate limited"}))
      end)

      assert {:error,
              %DecisionModelError{
                reason: :http,
                status: 429,
                retryable?: true,
                retry_after_ms: 2_000
              }} = DecisionModel.decide(systemone(base), @state, @questions)
    end

    test "400 saying the request is too long is :oversize", %{bypass: bypass, base: base} do
      Bypass.expect_once(bypass, "POST", "/v1/systemone", fn conn ->
        json(
          conn,
          400,
          ~s({"error":{"message":"The schema is too long for max_model_len 16384"}})
        )
      end)

      assert {:error, %DecisionModelError{reason: :oversize, status: 400, retryable?: false}} =
               DecisionModel.decide(systemone(base), @state, @questions)
    end

    test "other 4xx is a non-retryable :http error", %{bypass: bypass, base: base} do
      Bypass.expect_once(bypass, "POST", "/v1/systemone", fn conn ->
        json(conn, 400, ~s({"error":"unknown field instructions"}))
      end)

      assert {:error, %DecisionModelError{reason: :http, status: 400, retryable?: false}} =
               DecisionModel.decide(systemone(base), @state, @questions)
    end

    test "5xx is a retryable :http error", %{bypass: bypass, base: base} do
      Bypass.expect_once(bypass, "POST", "/v1/systemone", &json(&1, 503, ~s({"error":"busy"})))

      assert {:error, %DecisionModelError{reason: :http, status: 503, retryable?: true}} =
               DecisionModel.decide(systemone(base), @state, @questions)
    end

    # The Req backend on a Finch pool started for this test only. The shared
    # Nous.Finch pool keys idle connections by {scheme, host, port}; a pooled
    # connection to an earlier Bypass server on the same, since-reused port
    # would be picked and fail as :closed instead of reaching the listener.
    defmodule FreshPoolReq do
      @moduledoc false
      @behaviour Nous.HTTP.Backend

      @impl true
      def post(url, body, headers, opts) do
        Nous.HTTP.Backend.Req.post(url, body, headers, Keyword.put(opts, :finch_name, __MODULE__))
      end
    end

    # Not Bypass: when the client gives up it closes the socket, Cowboy then
    # kills the still-running Bypass handler with :shutdown, and Bypass
    # re-raises that exit in its on_exit check, so the test failed about half
    # the time depending on which side noticed first. A listener that reads
    # the request and never answers has no handler to kill.
    test "a server that does not answer in time is :timeout" do
      start_supervised!({Finch, name: FreshPoolReq})

      {:ok, listen} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      on_exit(fn -> :gen_tcp.close(listen) end)
      {:ok, port} = :inet.port(listen)

      test_pid = self()

      # The accepted socket is handed to the test process, which outlives the
      # task: if it closed with the task, the error would be :closed.
      server =
        Task.async(fn ->
          {:ok, socket} = :gen_tcp.accept(listen)
          {:ok, request} = :gen_tcp.recv(socket, 0)
          :ok = :gen_tcp.controlling_process(socket, test_pid)
          {socket, request}
        end)

      dm = systemone("http://localhost:#{port}", http_backend: FreshPoolReq)

      assert {:error, %DecisionModelError{reason: :timeout, retryable?: true}} =
               DecisionModel.decide(dm, @state, @questions, timeout: 50)

      # The request did reach the server: the timeout is the read, not a
      # failed connect.
      {socket, request} = Task.await(server)
      :gen_tcp.close(socket)
      assert request =~ "POST /v1/systemone"
    end

    test "a refused connection is :unavailable", %{bypass: bypass, base: base} do
      Bypass.down(bypass)

      assert {:error, %DecisionModelError{reason: :unavailable}} =
               DecisionModel.decide(systemone(base), @state, @questions)
    end

    test "a choice label that was not declared is :unknown_label", %{bypass: bypass, base: base} do
      response =
        ~s({"answers":{"verdict":{"type":"choice","choice":"evil","probabilities":{"safe":0.1,"evil":0.9},"confidence":0.8}},"usage":{"input_tokens":3,"output_tokens":0}})

      Bypass.expect_once(bypass, "POST", "/v1/systemone", &json(&1, 200, response))

      assert {:error, %DecisionModelError{reason: :unknown_label}} =
               DecisionModel.decide(systemone(base), @state, Keyword.take(@questions, [:verdict]))
    end

    test "an answer for an undeclared question id is :unknown_label", %{
      bypass: bypass,
      base: base
    } do
      response =
        ~s({"answers":{"prompt_injection":{"type":"noul","noul":0.1},"extra":{"type":"noul","noul":0.9}},"usage":{"input_tokens":3,"output_tokens":0}})

      Bypass.expect_once(bypass, "POST", "/v1/systemone", &json(&1, 200, response))

      questions = Keyword.take(@questions, [:prompt_injection])

      assert {:error, %DecisionModelError{reason: :unknown_label}} =
               DecisionModel.decide(systemone(base), @state, questions)
    end

    test "a score level outside the declared levels is :unknown_label", %{
      bypass: bypass,
      base: base
    } do
      response =
        ~s({"answers":{"severity":{"type":"score","score":1.0,"probabilities":{"0":0.5,"1":0.3,"2":0.1,"3":0.1},"confidence":0.2}},"usage":{"input_tokens":3,"output_tokens":0}})

      Bypass.expect_once(bypass, "POST", "/v1/systemone", &json(&1, 200, response))

      assert {:error, %DecisionModelError{reason: :unknown_label}} =
               DecisionModel.decide(
                 systemone(base),
                 @state,
                 Keyword.take(@questions, [:severity])
               )
    end

    for {problem, path, value} <- [
          {"a refusal", ~w(prompt_injection), %{type: "refusal"}},
          {"a negative binary probability", ~w(prompt_injection noul), -1.0e-7},
          {"confidence above one", ~w(verdict confidence), 1.0000001},
          {"a choice below the maximum", ~w(verdict choice), "suspicious"},
          {"a missing option despite full mass", ~w(verdict probabilities),
           %{safe: 1, blocked: 0}},
          {"too little choice mass", ~w(verdict probabilities safe), 0.8},
          {"an out-of-range option", ~w(verdict probabilities),
           %{safe: 1.0000001, suspicious: 0, blocked: 0}},
          {"two keys for one level", ~w(severity probabilities),
           %{"0" => 0.7, "1" => 0.2, "01" => 0.2, "2" => 0.1}},
          {"a missing level despite full mass", ~w(severity probabilities),
           %{"0" => 0.8, "2" => 0.2}},
          {"too much level mass", ~w(severity probabilities 0), 0.9},
          {"a score above the last level", ~w(severity score), 2.0000001}
        ] do
      test "rejects #{problem} instead of returning a partial result",
           %{bypass: bypass, base: base, plain: plain} do
        response =
          plain
          |> JSON.decode!()
          |> put_in(["answers" | unquote(path)], unquote(Macro.escape(value)))
          |> JSON.encode!()

        Bypass.expect_once(bypass, "POST", "/v1/systemone", &json(&1, 200, response))

        assert {:error, %DecisionModelError{reason: :invalid_response, backend: SystemOne}} =
                 DecisionModel.decide(systemone(base), @state, @questions)
      end
    end

    test "a missing answer is :invalid_response, never a default", %{bypass: bypass, base: base} do
      response = ~s({"answers":{},"usage":{"input_tokens":3,"output_tokens":0}})
      Bypass.expect_once(bypass, "POST", "/v1/systemone", &json(&1, 200, response))

      assert {:error, %DecisionModelError{reason: :invalid_response}} =
               DecisionModel.decide(systemone(base), @state, @questions)
    end
  end

  describe "UrlGuard" do
    # 0.0.0.0 ("this network") is on UrlGuard's blocklist and is not one of the
    # explicit loopback names, yet a connection to it reaches the loopback
    # Bypass listener. So the same server is refused without the opt-in and
    # answered with it.
    test "a private-network base_url is refused before any request is sent",
         %{bypass: bypass} do
      dm = systemone("http://0.0.0.0:#{bypass.port}")

      assert {:error, %DecisionModelError{reason: :unavailable, message: message}} =
               DecisionModel.decide(dm, @state, @questions)

      assert message =~ "SSRF"
    end

    test "allow_private_hosts: true lets that same base_url through",
         %{bypass: bypass, plain: plain} do
      Bypass.expect_once(bypass, "POST", "/v1/systemone", &json(&1, 200, plain))

      dm = systemone("http://0.0.0.0:#{bypass.port}", allow_private_hosts: true)
      assert {:ok, %Result{}} = DecisionModel.decide(dm, @state, @questions)
    end

    test "non-http schemes are refused" do
      dm = systemone("file:///etc/passwd")

      assert {:error, %DecisionModelError{reason: :unavailable}} =
               DecisionModel.decide(dm, @state, @questions)
    end
  end
end
