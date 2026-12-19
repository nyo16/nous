defmodule Nous.MonitoringTest do
  # One supervised exporter and one set of telemetry handlers per VM.
  use ExUnit.Case, async: false

  alias Nous.{Message, Monitoring, Tool, Usage}
  alias Nous.Telemetry.RunScope
  alias Nous.Test.ScriptedDispatcher

  @moduletag :capture_log

  defmodule RetryAgent do
    @moduledoc false
    @behaviour Nous.Agent.Behaviour
    alias Nous.Agents.BasicAgent

    @impl true
    defdelegate build_messages(agent, ctx), to: BasicAgent
    @impl true
    defdelegate get_tools(agent), to: BasicAgent
    @impl true
    defdelegate process_response(agent, message, ctx), to: BasicAgent

    @impl true
    def extract_output(agent, ctx) do
      case BasicAgent.extract_output(agent, ctx) do
        {:ok, "not final"} -> {:error, Nous.Errors.ValidationError.exception("retry")}
        result -> result
      end
    end
  end

  setup do
    previous = Application.fetch_env(:nous, :monitoring)

    on_exit(fn ->
      case previous do
        :error -> Application.delete_env(:nous, :monitoring)
        {:ok, opts} -> Application.put_env(:nous, :monitoring, opts)
      end
    end)

    bypass = Bypass.open()
    opts = [enabled: true, endpoint: "http://127.0.0.1:#{bypass.port}", api_key: key()]
    %{bypass: bypass, opts: opts}
  end

  defp key, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp start(opts, overrides \\ []) do
    Application.put_env(:nous, :monitoring, Keyword.merge(opts, overrides))
    start_supervised!(Monitoring)
  end

  defp observe(bypass, respond \\ fn _, _ -> 202 end) do
    parent = self()

    Bypass.expect(bypass, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      json = Jason.decode!(body)
      [auth] = Plug.Conn.get_req_header(conn, "authorization")
      ["application/json"] = Plug.Conn.get_req_header(conn, "content-type")
      send(parent, {:request, conn.method, conn.request_path, auth, json})
      Plug.Conn.send_resp(conn, respond.(auth, json), "{}")
    end)
  end

  defp requests(acc \\ []) do
    receive do
      {:request, method, path, auth, json} -> requests([{method, path, auth, json} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp agent(opts \\ []), do: Nous.new("openai:gpt-4o-mini", Keyword.put(opts, :name, "helper"))
  defp id(%{context: %{run: run}}), do: run.trace_id <> ":" <> run.agent_run_id

  test "disabled application runs without a handler, worker or captures" do
    ScriptedDispatcher.install(["answer"])
    assert {:ok, %{output: "answer"}} = result = Nous.run(agent(), "hello")
    assert Monitoring.capture_result(result) === result
    assert {:error, :disabled} = Monitoring.flush()

    refute Enum.any?(
             :telemetry.list_handlers([:nous, :agent, :run, :start]),
             &(&1.id == Monitoring)
           )
  end

  test "rejects ambiguous or insecure origins and invalid secrets without printing them", %{
    opts: opts
  } do
    for config <- [
          [endpoint: "http://example.org"],
          [endpoint: "http://127.0.0.1.example.org"],
          [endpoint: "https://user@monitor.example"],
          [endpoint: "https://monitor.example/private"],
          [endpoint: "https://monitor.example/?token=#{opts[:api_key]}"],
          [endpoint: "https://monitor.example/#private"],
          [endpoint: "https://monitor.example:0"],
          [endpoint: nil],
          [api_key: nil],
          [api_key: "too short"],
          [api_key: opts[:api_key] <> "\r\n"],
          [session_key: opts[:api_key]],
          [session_key: "too short"],
          [max_pending: 0],
          [capture_content: "true"]
        ] do
      Application.put_env(:nous, :monitoring, Keyword.merge(opts, config))
      error = assert_raise ArgumentError, fn -> Monitoring.start_link([]) end
      refute Exception.message(error) =~ opts[:api_key]
    end
  end

  test "rejects ambiguous destinations and never enables content outside Nous UI", %{opts: opts} do
    ui = Keyword.delete(opts, :enabled)
    collector = [endpoint: ui[:endpoint]]

    for settings <- [
          [backend: :unknown],
          [destinations: []],
          [destinations: [otlp: collector, otlp: collector]],
          [destinations: [nous_ui: ui, otlp: [capture_content: true] ++ collector]],
          [destinations: [langfuse: ui]],
          [destinations: [otlp: collector], api_key: ui[:api_key]],
          [backend: :otlp, endpoint: ui[:endpoint], capture_content: true]
        ] do
      Application.put_env(:nous, :monitoring, [enabled: true] ++ settings)
      error = assert_raise ArgumentError, fn -> Monitoring.start_link([]) end
      refute Exception.message(error) =~ ui[:api_key]
      assert {:error, :disabled} = Monitoring.flush()
    end
  end

  test "Langfuse groups agent, model and tool spans without forwarding the turn", %{
    opts: opts,
    bypass: bypass
  } do
    secret = key()
    session_key = key()
    parent = self()

    Bypass.expect(bypass, "POST", "/api/public/otel/v1/traces", fn conn ->
      assert ["Bearer " <> ^secret] = Plug.Conn.get_req_header(conn, "authorization")
      assert ["project"] = Plug.Conn.get_req_header(conn, "langfuse-project-id")
      assert ["4"] = Plug.Conn.get_req_header(conn, "x-langfuse-ingestion-version")
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(parent, {:span, body})
      Plug.Conn.send_resp(conn, 200, "{}")
    end)

    start(
      enabled: true,
      backend: :langfuse,
      endpoint: opts[:endpoint],
      project_id: "project",
      secret_key: secret,
      session_key: session_key
    )

    tool =
      Tool.from_function(fn _, _ -> "private result" end, name: "probe", description: "probe")

    ScriptedDispatcher.install([
      {:tool_calls, [{"probe", %{"arg" => "private"}}]},
      "private answer"
    ])

    assert {:ok, result} =
             turn =
             Nous.run(agent(tools: [tool]), "private prompt",
               deps: %{session_id: "private session"}
             )

    assert Monitoring.capture_result(turn) === turn
    assert %{sent: 4, failed: 0, dropped: 0} = Monitoring.flush(:infinity)

    spans =
      for _ <- 1..4 do
        assert_received {:span, body}
        refute body =~ "private"
        refute body =~ secret
        refute body =~ session_key
        span = trace_span(body)
        assert span["traceId"] == result.context.run.trace_id
        span
      end

    [first, tool_span, last, root] = spans
    assert root["spanId"] == result.context.run.agent_run_id
    refute root["parentSpanId"]

    for child <- [first, tool_span, last] do
      assert child["parentSpanId"] == root["spanId"]
    end

    assert [session] = spans |> Enum.map(&attribute(&1, "gen_ai.conversation.id")) |> Enum.uniq()
    assert session =~ ~r/^[0-9a-f]{64}$/
    assert attribute(tool_span, "gen_ai.tool.name") == "probe"
  end

  test "UI capture stays local when a second destination rejects every span", %{
    opts: opts,
    bypass: bypass
  } do
    observe(bypass)
    receiver = Bypass.open()
    token = key()
    parent = self()

    Bypass.expect(receiver, "POST", "/v1/traces", fn conn ->
      assert [^token] = Plug.Conn.get_req_header(conn, "authorization")
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(parent, {:collector, body})
      Plug.Conn.send_resp(conn, 401, "{}")
    end)

    ui = [endpoint: opts[:endpoint], api_key: opts[:api_key], capture_content: true]
    otlp = [endpoint: "http://127.0.0.1:#{receiver.port}", headers: [{"authorization", token}]]
    supervisor = start(enabled: true, destinations: [otlp: otlp, nous_ui: ui])

    for value <- [
          :sys.get_status(supervisor),
          :telemetry.list_handlers([:nous, :agent, :run, :start])
        ] do
      inspected = inspect(value, limit: :infinity)
      refute inspected =~ token
      refute inspected =~ opts[:api_key]
    end

    ScriptedDispatcher.install(["private answer"])
    assert {:ok, _} = Nous.run(agent(), "private prompt", deps: %{session_id: "private session"})

    assert %{
             sent: 4,
             failed: 2,
             dropped: 0,
             destinations: %{nous_ui: %{sent: 4, failed: 0}, otlp: %{sent: 0, failed: 2}}
           } = Monitoring.flush()

    assert [_, _, _, {"PUT", _, _, %{"input" => "private prompt", "output" => "private answer"}}] =
             requests()

    for _ <- 1..2 do
      assert_received {:collector, body}
      refute body =~ "private"
      refute body =~ opts[:api_key]
      refute body =~ "langfuse."
      refute attribute(trace_span(body), "gen_ai.conversation.id")
    end
  end

  test "a saturated destination does not drop or block another destination's spans", %{
    opts: opts,
    bypass: bypass
  } do
    parent = self()

    Bypass.expect(bypass, "POST", "/v1/traces", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(parent, {:delivered, trace_span(body)})
      Plug.Conn.send_resp(conn, 200, "{}")
    end)

    ui = [endpoint: opts[:endpoint], api_key: opts[:api_key], max_pending: 1]
    start(enabled: true, destinations: [nous_ui: ui, otlp: [endpoint: opts[:endpoint]]])
    :ok = :sys.suspend(Monitoring)

    try do
      ScriptedDispatcher.install(["answer"])
      assert {:ok, result} = Nous.run(agent(), "prompt")
      assert_receive {:delivered, model}, 2000
      assert_receive {:delivered, root}, 2000
      assert root["spanId"] == result.context.run.agent_run_id
      assert model["parentSpanId"] == root["spanId"]
      assert {:error, :timeout} = Monitoring.flush(1)
      Bypass.expect_once(bypass, "POST", "/api/telemetry", &Plug.Conn.send_resp(&1, 202, "{}"))
    after
      :sys.resume(Monitoring)
    end

    assert %{destinations: %{nous_ui: %{sent: 1, dropped: 2}, otlp: %{sent: 2, dropped: 0}}} =
             Monitoring.flush()
  end

  defp trace_span(body) do
    %{"resourceSpans" => [%{"scopeSpans" => [%{"spans" => [span]}]}]} = Jason.decode!(body)
    span
  end

  defp attribute(span, key) do
    Enum.find_value(span["attributes"], fn attr ->
      if attr["key"] == key, do: attr["value"]["stringValue"]
    end)
  end

  test "credentials are opaque in worker state, telemetry config and status", %{opts: opts} do
    session_key = key()
    pid = start(opts, endpoint: "https://monitor.example/", session_key: session_key)
    handlers = :telemetry.list_handlers([:nous, :agent, :run, :start])

    for secret <- [opts[:api_key], session_key],
        value <- [:sys.get_state(pid), :sys.get_status(pid), handlers] do
      refute inspect(value, limit: :infinity) =~ secret
    end
  end

  test "metadata-only records the run, model costs and tool outcomes without content", %{
    opts: opts,
    bypass: bypass
  } do
    observe(bypass)
    start(opts)

    tool =
      Tool.from_function(fn _ctx, _args -> "private result" end,
        name: "probe",
        description: "probe"
      )

    ScriptedDispatcher.install([
      {:tool_calls, [{"probe", %{"arg" => "private argument"}}]},
      "private answer"
    ])

    assert {:ok, result} =
             Nous.run(agent(tools: [tool]), "private prompt",
               deps: %{session_id: "private session"}
             )

    assert %{sent: 5, failed: 0, dropped: 0} = Monitoring.flush()
    requests = requests()
    refute Jason.encode!(Enum.map(requests, &elem(&1, 3))) =~ "private"
    auth = "Bearer " <> opts[:api_key]
    trace_id = id(result)

    for request <- requests do
      assert {"POST", "/api/telemetry", ^auth, %{"trace_id" => ^trace_id}} = request
    end

    [first, model, tool, final_model, last] = Enum.map(requests, &elem(&1, 3))

    assert %{
             "name" => "gen_ai.agent.invoke",
             "status" => nil,
             "end_time_unix_nano" => nil,
             "metadata" => %{"parent_agent_run_id" => nil}
           } = first

    refute Map.has_key?(first, "session_id")

    assert %{
             "name" => "gen_ai.tool",
             "attributes" => %{"gen_ai.tool.name" => "probe"},
             "status" => %{"code" => "OK"}
           } = tool

    assert %{
             "name" => "gen_ai.chat",
             "attributes" => %{
               "gen_ai.request.model" => "gpt-4o-mini",
               "gen_ai.provider.name" => "openai",
               "gen_ai.usage.input_tokens" => 10,
               "gen_ai.usage.output_tokens" => 5,
               "gen_ai.usage.total_tokens" => 15,
               "nous.cost_usd" => cost
             }
           } = model

    {:ok, price} = Usage.cost(%Usage{input_tokens: 10, output_tokens: 5}, "openai:gpt-4o-mini")
    assert cost == :erlang.float_to_binary(price.total, decimals: 6)
    assert final_model["span_id"] != model["span_id"]

    assert %{
             "name" => "gen_ai.agent.invoke",
             "status" => %{"code" => "OK"},
             "attributes" => %{
               "gen_ai.agent.name" => "helper",
               "nous.agent.requests" => 2,
               "nous.agent.tool_calls" => 1,
               "nous.agent.iterations" => 2
             }
           } = last

    assert last["end_time_unix_nano"] >= first["start_time_unix_nano"]
  end

  test "per-result capture is once-only, after the terminal, and never includes history", %{
    opts: opts,
    bypass: bypass
  } do
    observe(bypass)
    session_key = key()
    start(opts, session_key: session_key)
    ScriptedDispatcher.install(["first answer", "second answer"])
    assert {:ok, first} = turn = Nous.run(agent(), "first prompt", deps: %{session_id: "private"})
    assert turn === Monitoring.capture_result(turn)
    assert turn === Monitoring.capture_result(turn)
    assert {:ok, _} = Nous.run(agent(), "second prompt", context: first.context)
    assert %{sent: 7, failed: 0, dropped: 0} = Monitoring.flush()
    id = id(first)

    sid =
      Base.encode16(:crypto.mac(:hmac, :sha256, session_key, "nous-ui:session:v1:private"),
        case: :lower
      )

    assert [
             {"POST", _, _, %{"session_id" => ^sid}},
             _,
             {"POST", _, _, %{"trace_id" => ^id, "status" => %{"code" => "OK"}}},
             {"PUT", "/api/telemetry/capture", _, turn},
             {"POST", _, _, %{"session_id" => ^sid}},
             _,
             _
           ] = requests()

    assert turn == %{"trace_id" => id, "input" => "first prompt", "output" => "first answer"}
  end

  test "automatic capture covers normal and retry completions on both runner paths", %{
    opts: opts,
    bypass: bypass
  } do
    observe(bypass)
    start(opts, capture_content: true)
    input = String.duplicate("é", 8192)

    for retry <- [false, true], prompt <- [input, [messages: [Message.user(input)]]] do
      replies = if retry, do: ["not final", "answer"], else: ["answer"]
      ScriptedDispatcher.install(replies)
      runner = agent(behaviour_module: RetryAgent, structured_output: [max_retries: 1])
      assert {:ok, result} = turn = Nous.run(runner, prompt)
      assert Monitoring.capture_result(turn) === turn
      assert %{failed: 0, dropped: 0} = Monitoring.flush()
      trace_id = id(result)
      all = requests()

      assert [
               {"POST", _, _,
                %{
                  "trace_id" => ^trace_id,
                  "status" => %{"code" => "OK"},
                  "name" => "gen_ai.agent.invoke"
                }},
               {"PUT", _, _, %{"trace_id" => ^trace_id, "input" => ^input, "output" => "answer"}}
             ] = Enum.take(all, -2)

      assert Enum.count(all, &(elem(&1, 0) == "PUT")) == 1
      refute inspect(all) =~ "not final"
    end
  end

  test "nested and judge runs retain their identities but cannot capture", %{
    opts: opts,
    bypass: bypass
  } do
    observe(bypass)
    start(opts, capture_content: true)
    ScriptedDispatcher.install(["secret", "secret"])
    trace = RunScope.new_trace_id()
    parent = RunScope.new_agent_run_id()

    for scope <- [%{trace_id: trace, agent_run_id: parent}, %{trace_id: trace, role: :judge}] do
      assert {:ok, result} = RunScope.with_scope(scope, fn -> Nous.run(agent(), "secret") end)
      assert %{failed: 0} = Monitoring.flush()
      id = id(result)
      expected_parent = scope[:agent_run_id]
      assert String.starts_with?(id, trace <> ":")

      assert [
               {_, _, _,
                %{"trace_id" => ^id, "metadata" => %{"parent_agent_run_id" => ^expected_parent}}},
               {_, _, _, %{"trace_id" => ^id}},
               {_, _, _, %{"trace_id" => ^id}}
             ] = requests()
    end
  end

  test "structured strings, invalid, oversized and truncated turns are not captured", %{
    opts: opts,
    bypass: bypass
  } do
    observe(bypass)
    start(opts)
    ScriptedDispatcher.install(["yes", "answer"])

    assert {:ok, %{output: "yes"}} =
             choice = Nous.run(agent(output_type: {:choice, ["yes", "no"]}), "prompt")

    Monitoring.capture_result(choice)
    assert {:ok, result} = Nous.run(agent(), "hi")
    large = String.duplicate("é", 8193)

    for invalid <- [
          %{result | new_messages_truncated?: true},
          %{result | new_messages: []},
          %{result | new_messages: [Message.system("private")]},
          %{result | new_messages: [Message.user(large)]},
          %{result | output: %{"secret" => "text"}},
          %{result | output: large},
          %{result | output: ""},
          %{result | output: <<255>>},
          %{result | output: <<0>>}
        ] do
      assert {:ok, ^invalid} = Monitoring.capture_result({:ok, invalid})
    end

    assert %{sent: 6, failed: 0} = Monitoring.flush()
    assert Enum.all?(requests(), &(elem(&1, 0) == "POST"))
  end

  test "failed turns send only sanitized model and terminal errors", %{opts: opts, bypass: bypass} do
    observe(bypass)
    start(opts, capture_content: true)
    ScriptedDispatcher.install([{:error, :private_provider_failure}])
    assert {:error, :private_provider_failure} = result = Nous.run(agent(), "private")
    assert Monitoring.capture_result(result) == result
    assert %{sent: 3, failed: 0} = Monitoring.flush()
    assert [_, {_, _, _, model}, {_, _, _, terminal}] = requests()

    for json <- [model, terminal] do
      assert json["error"] == %{"kind" => "error"}
      assert json["status"] == %{"code" => "ERROR"}
      refute Jason.encode!(json) =~ "private"
    end
  end

  test "lazy streams stop on enumeration without capture; eager streamed runs capture", %{
    opts: opts,
    bypass: bypass
  } do
    observe(bypass)
    start(opts, capture_content: true)
    ScriptedDispatcher.install_stream([{:text_delta, "streamed"}, {:finish, "stop"}])
    assert {:ok, stream} = Nous.run_stream(agent(), "input")
    assert %{sent: 1} = Monitoring.flush()
    assert [{_, _, _, %{"trace_id" => id, "status" => nil}}] = requests()

    assert {:complete, %{output: "streamed"}} =
             Task.async(fn -> Enum.to_list(stream) |> List.last() end) |> Task.await()

    assert %{sent: 3} = Monitoring.flush()

    assert [
             {_, _, _, %{"trace_id" => ^id, "name" => "gen_ai.chat"}},
             {_, _, _, %{"trace_id" => ^id, "status" => %{"code" => "OK"}}}
           ] = requests()

    assert {:ok, %{output: "streamed"}} = Nous.run(agent(), "input", stream: true)
    assert %{sent: 7} = Monitoring.flush()
    assert {"PUT", _, _, %{"output" => "streamed"}} = List.last(requests())
  end

  test "concurrent runs remain ordered and use only the active project", %{
    opts: opts,
    bypass: bypass
  } do
    observe(bypass)
    start(opts, capture_content: true)
    ScriptedDispatcher.install(fn _ -> "answer" end)

    runs =
      1..6
      |> Enum.map(fn n -> Task.async(fn -> Nous.run(agent(), "prompt #{n}") end) end)
      |> Task.await_many()

    assert %{sent: 24, failed: 0, dropped: 0} = Monitoring.flush()
    grouped = Enum.group_by(requests(), fn {_, _, _, json} -> json["trace_id"] end)
    auth = "Bearer " <> opts[:api_key]

    for {{:ok, result}, n} <- Enum.with_index(runs, 1) do
      input = "prompt #{n}"

      assert [
               {"POST", _, ^auth, %{"name" => "gen_ai.agent.invoke", "status" => nil}},
               {"POST", _, ^auth, %{"name" => "gen_ai.chat"}},
               {"POST", _, ^auth,
                %{"name" => "gen_ai.agent.invoke", "status" => %{"code" => "OK"}}},
               {"PUT", _, ^auth, %{"input" => ^input, "output" => "answer"}}
             ] = grouped[id(result)]
    end
  end

  test "overload drops new events without waiting for the exporter", %{opts: opts, bypass: bypass} do
    observe(bypass)
    pid = start(opts, max_pending: 1)
    :ok = :sys.suspend(pid)

    try do
      ScriptedDispatcher.install(["answer"])
      assert {:ok, %{output: "answer"}} = Nous.run(agent(), "prompt")
      assert {:error, :timeout} = Monitoring.flush(1)
    after
      :sys.resume(pid)
    end

    assert %{sent: 1, failed: 0, dropped: 2} = Monitoring.flush()
    assert [{"POST", _, _, %{"status" => nil}}] = requests()
  end

  test "offline delivery fails independently of the run and resumes without replay", %{
    opts: opts,
    bypass: bypass
  } do
    :ok = Bypass.down(bypass)
    start(opts, capture_content: true)
    ScriptedDispatcher.install(["first", "second"])
    assert {:ok, %{output: "first"}} = Nous.run(agent(), "private")
    assert %{sent: 0, failed: 3} = Monitoring.flush()

    :ok = Bypass.up(bypass)
    observe(bypass)
    assert {:ok, %{output: "second"}} = Nous.run(agent(), "next")
    assert %{sent: 4, failed: 3} = Monitoring.flush()
    refute inspect(requests()) =~ "private"
  end

  test "a denied terminal prevents capture, and a denied capture is not retried", %{
    opts: opts,
    bypass: bypass
  } do
    observe(bypass, fn _, body ->
      cond do
        Map.has_key?(body, "input") -> 403
        body["attributes"]["gen_ai.agent.name"] == "rejected" and body["status"] != nil -> 401
        true -> 202
      end
    end)

    start(opts)
    ScriptedDispatcher.install(["answer", "answer"])

    rejected = Nous.new("openai:gpt-4o-mini", name: "rejected")
    assert {:ok, _} = turn = Nous.run(rejected, "private")
    Monitoring.capture_result(turn)
    assert %{sent: 2, failed: 1} = Monitoring.flush()
    assert Enum.all?(requests(), &(elem(&1, 0) == "POST"))

    assert {:ok, _} = turn = Nous.run(agent(), "authorized event")
    Monitoring.capture_result(turn)
    Monitoring.capture_result(turn)
    assert %{sent: 5, failed: 2} = Monitoring.flush()
    assert Enum.count(requests(), &(elem(&1, 0) == "PUT")) == 1
  end

  test "restart replaces the handler and key, and cannot capture a previous project's turn", %{
    opts: opts,
    bypass: bypass
  } do
    new_key = key()
    new_auth = "Bearer " <> new_key
    observe(bypass, fn auth, _ -> if auth == new_auth, do: 202, else: 401 end)
    Application.put_env(:nous, :monitoring, opts)

    supervisor =
      start_supervised!(%{
        id: :monitoring_supervisor,
        type: :supervisor,
        start: {Supervisor, :start_link, [[Monitoring], [strategy: :one_for_one]]}
      })

    ScriptedDispatcher.install(["first", "second"])
    assert {:ok, _} = previous = Nous.run(agent(), "private")
    assert %{sent: 0, failed: 3} = Monitoring.flush()
    requests()

    :ok = Supervisor.terminate_child(supervisor, Monitoring)

    refute Enum.any?(
             :telemetry.list_handlers([:nous, :agent, :run, :start]),
             &(&1.id == Monitoring)
           )

    Application.put_env(:nous, :monitoring, Keyword.put(opts, :api_key, new_key))
    {:ok, _} = Supervisor.restart_child(supervisor, Monitoring)
    Monitoring.capture_result(previous)
    assert {:ok, _} = Nous.run(agent(), "new")
    assert %{sent: 3, failed: 0} = Monitoring.flush()
    for request <- requests(), do: assert({"POST", _, ^new_auth, _} = request)
  end

  test "a killed worker leaves no duplicate handler after replacement", %{
    opts: opts,
    bypass: bypass
  } do
    observe(bypass)
    Application.put_env(:nous, :monitoring, opts)
    old = start_supervised!(Monitoring, restart: :temporary)
    ScriptedDispatcher.install(["old", "new"])
    assert {:ok, _} = previous = Nous.run(agent(), "private")
    assert %{sent: 3} = Monitoring.flush()
    requests()

    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old, :killed}
    start_supervised!(Monitoring, id: :replacement)
    Monitoring.capture_result(previous)
    assert {:ok, _} = Nous.run(agent(), "new")
    assert %{sent: 3, failed: 0} = Monitoring.flush()
    assert [{"POST", _, _, _}, {"POST", _, _, _}, {"POST", _, _, _}] = requests()
  end

  test "the standalone bridge and native exporter cannot send the same run", %{
    opts: opts,
    bypass: bypass
  } do
    Application.put_env(:nous, :monitoring, opts)
    Process.register(self(), NousUiBridge)
    assert {:error, :standalone_bridge_running} = Monitoring.start_link([])
    Process.unregister(NousUiBridge)

    observe(bypass)
    start(opts)
    ScriptedDispatcher.install(["one", "two"])
    Process.register(self(), NousUiBridge)
    assert {:ok, _} = Nous.run(agent(), "one")
    assert %{sent: 0, dropped: 3} = Monitoring.flush()
    Process.unregister(NousUiBridge)
    assert {:ok, _} = Nous.run(agent(), "two")
    assert %{sent: 3, dropped: 3} = Monitoring.flush()
  end

  test "a stalled response times out and does not log secrets or provider content", %{opts: opts} do
    # Own the socket: the client deliberately disconnects mid-response, which
    # can terminate a Cowboy handler before Bypass records its expectation.
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, packet: :line])

    {:ok, port} = :inet.port(listener)
    start(opts, endpoint: "http://127.0.0.1:#{port}")
    ScriptedDispatcher.install_stream([{:text_delta, "private answer"}])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _stream} = Nous.run_stream(agent(), "private prompt")
        {:ok, socket} = :gen_tcp.accept(listener, 2000)
        :gen_tcp.close(listener)
        assert {:ok, "POST /api/telemetry HTTP/1.1\r\n"} = :gen_tcp.recv(socket, 0, 2000)
        :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nprivate body")
        assert %{sent: 0, failed: 1} = Monitoring.flush(3000)
        :gen_tcp.close(socket)
      end)

    refute log =~ opts[:api_key]
    refute log =~ "private prompt"
    refute log =~ "private body"
  end

  test "redirects and oversized responses fail without following or retrying", %{
    opts: opts,
    bypass: bypass
  } do
    trap = Bypass.open()
    parent = self()

    Bypass.stub(trap, "POST", "/leak", fn conn ->
      send(parent, :redirected)
      Plug.Conn.send_resp(conn, 200, "")
    end)

    Bypass.expect(bypass, "POST", "/api/telemetry", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      if Jason.decode!(body)["status"] == nil do
        conn
        |> Plug.Conn.put_resp_header("location", "http://127.0.0.1:#{trap.port}/leak")
        |> Plug.Conn.send_resp(307, "")
      else
        Plug.Conn.send_resp(conn, 200, String.duplicate("x", 65_537))
      end
    end)

    start(opts)
    ScriptedDispatcher.install(["answer"])
    assert {:ok, _} = Nous.run(agent(), "prompt")
    assert %{sent: 0, failed: 3} = Monitoring.flush()
    refute_received :redirected
  end

  test "an untrusted local TLS peer cannot receive a bearer", %{opts: opts} do
    signing = [key: {:rsa, 2048, 65_537}, digest: :sha256]
    cert = :public_key.pkix_test_data(%{root: signing, peer: signing})
    {:ok, listener} = :ssl.listen(0, [ip: {127, 0, 0, 1}, active: false, mode: :binary] ++ cert)
    {:ok, {_, port}} = :ssl.sockname(listener)

    server =
      Task.async(fn ->
        {:ok, socket} = :ssl.transport_accept(listener, 5000)
        :ssl.handshake(socket, 5000)
      end)

    try do
      start(opts, endpoint: "https://127.0.0.1:#{port}")
      ScriptedDispatcher.install_stream([{:text_delta, "answer"}])
      assert {:ok, _stream} = Nous.run_stream(agent(), "prompt")
      assert %{sent: 0, failed: 1} = Monitoring.flush()
      assert {:error, _} = Task.await(server)
    after
      :ssl.close(listener)
    end
  end

  test "exporter never publishes the bearer or captured turn in HTTP or run-stop telemetry", %{
    opts: opts,
    bypass: bypass
  } do
    observe(bypass)
    start(opts, capture_content: true)
    events = [[:finch, :request, :start], [:finch, :request, :stop], [:nous, :agent, :run, :stop]]
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach_many(handler, events, &__MODULE__.observe_public/4, self())

    try do
      ScriptedDispatcher.install(["private answer"])
      assert {:ok, _} = Nous.run(agent(), "private input")
      assert %{sent: 4} = Monitoring.flush()
      assert_received {:public, [:nous, :agent, :run, :stop], metadata}
      refute inspect(metadata) =~ "private"
      refute_received {:public, [:finch | _], _}
    after
      :telemetry.detach(handler)
    end
  end

  test "automatic capture skips flattened image URLs and length-limited completions", %{
    opts: opts,
    bypass: bypass
  } do
    observe(bypass)
    start(opts, capture_content: true)
    input = Message.user([Nous.Message.ContentPart.image_url("https://private.example/image")])

    truncated =
      Message.assistant("partial", metadata: %{usage: %Usage{}, finish_reason: "length"})

    ScriptedDispatcher.install(["answer", {:ok, truncated}])
    assert {:ok, _} = Nous.run(agent(), messages: [input])
    assert {:ok, _} = Nous.run(agent(), "prompt")
    assert %{sent: 6, failed: 0} = Monitoring.flush()
    assert Enum.all?(requests(), &(elem(&1, 0) == "POST"))
  end

  test "the model that served a fallback is priced including cache usage", %{
    opts: opts,
    bypass: bypass
  } do
    observe(bypass)
    start(opts)

    meta = %{
      trace_id: RunScope.new_trace_id(),
      agent_run_id: RunScope.new_agent_run_id(),
      model_provider: :openai,
      model_name: "unpriced",
      active_model_provider: :openai,
      active_model_name: "gpt-4o",
      response: Message.assistant("private")
    }

    usage = %{
      input_tokens: 1000,
      output_tokens: 10,
      total_tokens: 1010,
      cache_read_input_tokens: 500
    }

    :telemetry.execute([:nous, :agent, :model, :stop], usage, meta)
    assert %{sent: 1} = Monitoring.flush()
    assert [{_, _, _, %{"attributes" => attrs}}] = requests()
    {:ok, price} = Usage.cost(struct(Usage, usage), "openai:gpt-4o")
    assert attrs["gen_ai.request.model"] == "gpt-4o"
    assert attrs["nous.cost_usd"] == :erlang.float_to_binary(price.total, decimals: 6)
    refute inspect(attrs) =~ "private"
  end

  test "a forbidden capture never logs its bearer, text or rejection body", %{
    opts: opts,
    bypass: bypass
  } do
    Bypass.expect(bypass, "POST", "/api/telemetry", &Plug.Conn.send_resp(&1, 202, ""))

    Bypass.expect_once(bypass, "PUT", "/api/telemetry/capture", fn conn ->
      {:ok, _, conn} = Plug.Conn.read_body(conn)
      Plug.Conn.send_resp(conn, 403, "private rejection")
    end)

    start(opts, capture_content: true)
    ScriptedDispatcher.install(["private answer"])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} = Nous.run(agent(), "private input")
        assert %{sent: 3, failed: 1} = Monitoring.flush()
      end)

    refute log =~ opts[:api_key]
    refute log =~ "private"
  end

  def observe_public(event, _measurements, metadata, parent) do
    send(parent, {:public, event, metadata})
  end
end
