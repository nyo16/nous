defmodule Nous.Hook.RunnerTest do
  use ExUnit.Case, async: true

  alias Nous.Hook
  alias Nous.Hook.{Registry, Runner}

  defp make_hook(event, handler, opts \\ []) do
    %Hook{
      event: event,
      type: Keyword.get(opts, :type, :function),
      handler: handler,
      matcher: Keyword.get(opts, :matcher),
      priority: Keyword.get(opts, :priority, 100),
      timeout: Keyword.get(opts, :timeout, 10_000),
      name: Keyword.get(opts, :name),
      fail_closed: Keyword.get(opts, :fail_closed, false)
    }
  end

  describe "run/3 with nil registry" do
    test "returns :allow" do
      assert Runner.run(nil, :pre_tool_use, %{}) == :allow
    end
  end

  describe "run/3 with empty registry" do
    test "returns :allow when no hooks match" do
      registry = Registry.new()
      assert Runner.run(registry, :pre_tool_use, %{tool_name: "test"}) == :allow
    end
  end

  describe "blocking events (pre_tool_use)" do
    test "allows when all hooks return :allow" do
      hooks = [
        make_hook(:pre_tool_use, fn _, _ -> :allow end, name: "h1"),
        make_hook(:pre_tool_use, fn _, _ -> :allow end, name: "h2")
      ]

      registry = Registry.from_hooks(hooks)
      assert Runner.run(registry, :pre_tool_use, %{tool_name: "test"}) == :allow
    end

    test "denies when any hook returns :deny" do
      hooks = [
        make_hook(:pre_tool_use, fn _, _ -> :allow end, name: "h1", priority: 1),
        make_hook(:pre_tool_use, fn _, _ -> :deny end, name: "h2", priority: 2)
      ]

      registry = Registry.from_hooks(hooks)
      assert Runner.run(registry, :pre_tool_use, %{tool_name: "test"}) == :deny
    end

    test "denies with reason" do
      hook = make_hook(:pre_tool_use, fn _, _ -> {:deny, "not allowed"} end)
      registry = Registry.from_hooks([hook])
      assert Runner.run(registry, :pre_tool_use, %{tool_name: "test"}) == {:deny, "not allowed"}
    end

    test "short-circuits on first deny" do
      # Track which hooks run
      test_pid = self()

      hooks = [
        make_hook(
          :pre_tool_use,
          fn _, _ ->
            send(test_pid, :hook_1_ran)
            :deny
          end,
          priority: 1
        ),
        make_hook(
          :pre_tool_use,
          fn _, _ ->
            send(test_pid, :hook_2_ran)
            :allow
          end,
          priority: 2
        )
      ]

      registry = Registry.from_hooks(hooks)
      assert Runner.run(registry, :pre_tool_use, %{tool_name: "test"}) == :deny

      assert_received :hook_1_ran
      refute_received :hook_2_ran
    end

    test "applies modifications to later hooks and returns them to the caller" do
      hooks = [
        make_hook(
          :pre_tool_use,
          fn _, _ ->
            {:modify, %{arguments: %{"modified" => true}}}
          end,
          priority: 1
        ),
        make_hook(
          :pre_tool_use,
          fn _, payload ->
            if payload[:arguments][:modified] || payload.arguments["modified"] do
              :allow
            else
              :deny
            end
          end,
          priority: 2
        )
      ]

      registry = Registry.from_hooks(hooks)

      # Used to return :allow here, which silently dropped the rewrite: the
      # agent runner's "hook modified the arguments" branch was unreachable
      # and a sanitising pre_tool_use hook changed nothing.
      assert Runner.run(registry, :pre_tool_use, %{tool_name: "test", arguments: %{}}) ==
               {:modify, %{arguments: %{"modified" => true}}}
    end

    test "a later blocking hook still wins over an earlier modification" do
      modify = fn _, _ -> {:modify, %{arguments: %{"x" => 1}}} end

      hooks = [
        make_hook(:pre_tool_use, modify, priority: 1),
        make_hook(:pre_tool_use, fn _, _ -> {:deny, "no"} end, priority: 2)
      ]

      registry = Registry.from_hooks(hooks)

      assert Runner.run(registry, :pre_tool_use, %{tool_name: "test", arguments: %{}}) ==
               {:deny, "no"}
    end

    test "errors fail open by default" do
      hook = make_hook(:pre_tool_use, fn _, _ -> raise "boom" end)
      registry = Registry.from_hooks([hook])
      assert Runner.run(registry, :pre_tool_use, %{tool_name: "test"}) == :allow
    end

    test "errors fail closed when fail_closed: true" do
      # Security-sensitive hooks opt in to fail-closed so a crashing
      # deny-hook can't be silently bypassed.
      hook = make_hook(:pre_tool_use, fn _, _ -> raise "boom" end, fail_closed: true)
      registry = Registry.from_hooks([hook])

      assert {:deny, reason} = Runner.run(registry, :pre_tool_use, %{tool_name: "test"})
      assert reason =~ "fail_closed"
    end
  end

  describe "per-hook failure policy on :pre_tool_use" do
    test "crashes, timeouts, command exits and invalid verdicts warn or deny" do
      cases = [
        {"crash", [handler: fn _, _ -> raise "policy crash" end], "policy crash"},
        {"timeout", [type: :module, handler: __MODULE__.SlowHook, timeout: 0], "timeout"},
        {"exit", [type: :command, handler: ["/bin/sh", "-c", "cat >/dev/null; exit 7"]], "7"},
        {"malformed", [type: :command, handler: ["/bin/sh", "-c", "cat >/dev/null; echo bad"]],
         "invalid_command_json"},
        {"unknown", [type: :command, handler: ["/bin/sh", "-c", "cat >/dev/null; echo '{}'"]],
         "invalid_command_verdict"},
        {"invalid", [handler: fn _, _ -> :ok end], "invalid_hook_result"}
      ]

      for {name, opts, cause} <- cases, closed? <- [false, true] do
        hook = Hook.new(:pre_tool_use, [name: name, fail_closed: closed?] ++ opts)

        log =
          ExUnit.CaptureLog.capture_log([level: :warning], fn ->
            result = Runner.run(Registry.from_hooks([hook]), :pre_tool_use, %{tool_name: "test"})

            if closed? do
              assert {:deny, reason} = result
              assert reason =~ "fail_closed"
              assert reason =~ cause
            else
              assert result == :allow
            end
          end)

        if closed? do
          refute log =~ "#{inspect(name)} failed open"
        else
          assert log =~ "#{inspect(name)} failed open on pre_tool_use"
          assert log =~ cause
        end
      end
    end
  end

  describe "non-blocking events (post_tool_use)" do
    test "collects modifications" do
      hooks = [
        make_hook(:post_tool_use, fn _, _ -> {:modify, %{extra: "data"}} end),
        make_hook(:post_tool_use, fn _, _ -> :allow end)
      ]

      registry = Registry.from_hooks(hooks)

      assert Runner.run(registry, :post_tool_use, %{tool_name: "test"}) ==
               {:modify, %{extra: "data"}}
    end

    test "merges multiple modifications" do
      hooks = [
        make_hook(:post_tool_use, fn _, _ -> {:modify, %{a: 1}} end, priority: 1),
        make_hook(:post_tool_use, fn _, _ -> {:modify, %{b: 2}} end, priority: 2)
      ]

      registry = Registry.from_hooks(hooks)

      assert Runner.run(registry, :post_tool_use, %{tool_name: "test"}) ==
               {:modify, %{a: 1, b: 2}}
    end

    test "runs all hooks even if one errors" do
      test_pid = self()

      hooks = [
        make_hook(:post_tool_use, fn _, _ -> raise "boom" end, priority: 1),
        make_hook(
          :post_tool_use,
          fn _, _ ->
            send(test_pid, :hook_2_ran)
            :allow
          end,
          priority: 2
        )
      ]

      registry = Registry.from_hooks(hooks)
      Runner.run(registry, :post_tool_use, %{tool_name: "test"})

      assert_received :hook_2_ran
    end
  end

  describe "equal priorities" do
    test "hooks with the same priority run in registration order" do
      test_pid = self()

      hooks =
        for name <- ["a", "b", "c"] do
          make_hook(
            :pre_tool_use,
            fn _, _ ->
              send(test_pid, {:ran, name})
              :allow
            end,
            name: name
          )
        end

      assert Runner.run(Registry.from_hooks(hooks), :pre_tool_use, %{tool_name: "t"}) == :allow

      # Each hook runs to completion before the next starts, so mailbox order
      # is execution order.
      ran =
        for _ <- 1..3 do
          receive do
            {:ran, name} -> name
          after
            1_000 -> :missing
          end
        end

      assert ran == ~w(a b c)
    end

    test "a modification from an earlier-registered equal-priority hook reaches the next one" do
      hooks = [
        make_hook(:pre_tool_use, fn _, _ -> {:modify, %{arguments: %{"x" => 1}}} end, name: "a"),
        make_hook(
          :pre_tool_use,
          fn _, %{arguments: args} -> if args == %{"x" => 1}, do: :allow, else: :deny end,
          name: "b"
        )
      ]

      assert {:modify, %{arguments: %{"x" => 1}}} =
               Runner.run(Registry.from_hooks(hooks), :pre_tool_use, %{
                 tool_name: "t",
                 arguments: %{}
               })
    end
  end

  describe "fail_closed on :post_tool_use" do
    setup do
      ref = :telemetry_test.attach_event_handlers(self(), [[:nous, :hook, :failed_closed]])
      %{ref: ref}
    end

    test "an erroring fail_closed hook withholds the result and later hooks cannot restore it",
         %{ref: ref} do
      hooks = [
        make_hook(:post_tool_use, fn _, _ -> raise "boom" end,
          name: "redactor",
          priority: 1,
          fail_closed: true
        ),
        make_hook(:post_tool_use, fn _, %{result: r} -> {:modify, %{result: r}} end, priority: 2)
      ]

      assert Runner.run(Registry.from_hooks(hooks), :post_tool_use, %{
               tool_name: "t",
               result: "secret"
             }) == {:modify, %{result: "[tool result withheld: hook error]"}}

      assert_received {[:nous, :hook, :failed_closed], ^ref, _,
                       %{event: :post_tool_use, hook_name: "redactor"}}
    end

    test "a non-fail_closed hook error still fails open", %{ref: ref} do
      hook = make_hook(:post_tool_use, fn _, _ -> raise "boom" end)

      assert Runner.run(Registry.from_hooks([hook]), :post_tool_use, %{
               tool_name: "t",
               result: "ok"
             }) == :allow

      refute_received {[:nous, :hook, :failed_closed], ^ref, _, _}
    end

    test "fail_closed on another non-blocking event fails open" do
      hook = make_hook(:session_end, fn _, _ -> raise "boom" end, fail_closed: true)
      assert Runner.run(Registry.from_hooks([hook]), :session_end, %{}) == :allow
    end
  end

  describe "timeout" do
    test "a function hook that overruns its timeout is killed and fails closed" do
      test_pid = self()

      hook =
        make_hook(
          :pre_tool_use,
          fn _, _ ->
            send(test_pid, {:hook_pid, self()})
            Process.sleep(:infinity)
          end,
          timeout: 50,
          fail_closed: true
        )

      {elapsed_us, result} =
        :timer.tc(fn ->
          Runner.run(Registry.from_hooks([hook]), :pre_tool_use, %{tool_name: "t"})
        end)

      assert {:deny, reason} = result
      assert reason =~ "timeout"
      assert elapsed_us < 2_000_000

      assert_received {:hook_pid, hook_pid}
      refute Process.alive?(hook_pid)
    end

    test "a timed-out hook without fail_closed fails open" do
      hook = make_hook(:pre_tool_use, fn _, _ -> Process.sleep(:infinity) end, timeout: 20)
      assert Runner.run(Registry.from_hooks([hook]), :pre_tool_use, %{tool_name: "t"}) == :allow
    end

    test "a timed-out fail_closed :post_tool_use hook withholds the result" do
      hook =
        make_hook(:post_tool_use, fn _, _ -> Process.sleep(:infinity) end,
          timeout: 20,
          fail_closed: true
        )

      assert Runner.run(Registry.from_hooks([hook]), :post_tool_use, %{
               tool_name: "t",
               result: "secret"
             }) == {:modify, %{result: "[tool result withheld: hook error]"}}
    end

    test "a module hook is bounded too" do
      hook =
        make_hook(:pre_tool_use, __MODULE__.SlowHook,
          type: :module,
          timeout: 20,
          fail_closed: true
        )

      assert {:deny, _} =
               Runner.run(Registry.from_hooks([hook]), :pre_tool_use, %{tool_name: "t"})
    end

    test "a bounded hook runs with the caller in $callers" do
      test_pid = self()

      hook =
        make_hook(:pre_tool_use, fn _, _ ->
          if test_pid in Process.get(:"$callers", []), do: :allow, else: :deny
        end)

      assert Runner.run(Registry.from_hooks([hook]), :pre_tool_use, %{tool_name: "t"}) == :allow
    end

    test "timeout: :infinity runs the hook in the calling process" do
      test_pid = self()
      Process.put(:hook_marker, :present)

      hook =
        make_hook(
          :pre_tool_use,
          fn _, _ ->
            if self() == test_pid and Process.get(:hook_marker) == :present,
              do: :allow,
              else: :deny
          end,
          timeout: :infinity
        )

      assert Runner.run(Registry.from_hooks([hook]), :pre_tool_use, %{tool_name: "t"}) == :allow
    end

    test "a hook task dies with the process running the hook" do
      test_pid = self()

      hook =
        make_hook(:pre_tool_use, fn _, _ ->
          send(test_pid, {:hook_pid, self()})
          Process.sleep(:infinity)
        end)

      caller =
        spawn(fn -> Runner.run(Registry.from_hooks([hook]), :pre_tool_use, %{tool_name: "t"}) end)

      assert_receive {:hook_pid, hook_pid}, 1_000
      ref = Process.monitor(hook_pid)

      # How Nous.AgentServer cancels a run.
      Process.exit(caller, :shutdown)

      assert_receive {:DOWN, ^ref, :process, ^hook_pid, _}, 1_000
    end

    test "an invalid timeout is a hook error, not a crash" do
      hook = make_hook(:pre_tool_use, fn _, _ -> :allow end, timeout: nil, fail_closed: true)

      assert {:deny, reason} =
               Runner.run(Registry.from_hooks([hook]), :pre_tool_use, %{tool_name: "t"})

      assert reason =~ "invalid_timeout"
    end

    test "control: an invalid timeout without fail_closed fails open" do
      hook = make_hook(:pre_tool_use, fn _, _ -> :deny end, timeout: nil)
      assert Runner.run(Registry.from_hooks([hook]), :pre_tool_use, %{tool_name: "t"}) == :allow
    end

    test "Hook.new/2 rejects a timeout the runner cannot enforce" do
      for timeout <- [nil, -1, "10s", 1.5] do
        assert_raise ArgumentError, ~r/:timeout/, fn ->
          Hook.new(:pre_tool_use, handler: fn _, _ -> :allow end, timeout: timeout)
        end
      end

      assert %Hook{timeout: :infinity} =
               Hook.new(:pre_tool_use, handler: fn _, _ -> :allow end, timeout: :infinity)
    end

    test "a :command hook that ignores SIGTERM stays within timeout + kill grace" do
      # On `:timeout` NetRunner SIGTERMs and waits a fixed 5 s before SIGKILL,
      # so a hook that traps TERM used to overrun its timeout by 5 s. The runner
      # spawns through `Nous.Sandbox.run/2`, which caps that wait.
      timeout = 300

      hook = %Hook{
        event: :pre_tool_use,
        type: :command,
        handler: ["/bin/sh", "-c", "trap '' TERM; cat >/dev/null; sleep 30"],
        name: "term_ignorer",
        timeout: timeout,
        fail_closed: true
      }

      {elapsed_us, _log} =
        :timer.tc(fn ->
          ExUnit.CaptureLog.capture_log(fn ->
            send(
              self(),
              {:hook_result,
               Runner.run(Registry.from_hooks([hook]), :pre_tool_use, %{tool_name: "t"})}
            )
          end)
        end)

      assert_received {:hook_result, {:deny, reason}}
      assert reason =~ "timeout"
      assert div(elapsed_us, 1_000) < timeout + Nous.Sandbox.kill_timeout_ms() + 1_500
    end
  end

  defmodule SlowHook do
    @behaviour Nous.Hook
    @impl true
    def handle(_event, _payload), do: Process.sleep(:infinity)
  end

  describe "module-based hooks" do
    defmodule AllowHook do
      @behaviour Nous.Hook
      @impl true
      def handle(_event, _payload), do: :allow
    end

    defmodule DenyHook do
      @behaviour Nous.Hook
      @impl true
      def handle(_event, %{tool_name: "dangerous"}), do: :deny
      def handle(_event, _payload), do: :allow
    end

    test "module hook that allows" do
      hook = make_hook(:pre_tool_use, AllowHook, type: :module)
      registry = Registry.from_hooks([hook])
      assert Runner.run(registry, :pre_tool_use, %{tool_name: "test"}) == :allow
    end

    test "module hook that denies" do
      hook = make_hook(:pre_tool_use, DenyHook, type: :module)
      registry = Registry.from_hooks([hook])
      assert Runner.run(registry, :pre_tool_use, %{tool_name: "dangerous"}) == :deny
      assert Runner.run(registry, :pre_tool_use, %{tool_name: "safe"}) == :allow
    end

    defmodule RaisingHook do
      @behaviour Nous.Hook
      @impl true
      def handle(_event, _payload), do: raise("boom")
    end

    defmodule ThrowingHook do
      @behaviour Nous.Hook
      @impl true
      def handle(_event, _payload), do: throw(:boom)
    end

    test "a raising module hook is contained, not fatal" do
      hook = make_hook(:pre_tool_use, RaisingHook, type: :module)
      registry = Registry.from_hooks([hook])
      assert Runner.run(registry, :pre_tool_use, %{tool_name: "test"}) == :allow
    end

    test "a throwing module hook is contained, not fatal" do
      hook = make_hook(:pre_tool_use, ThrowingHook, type: :module)
      registry = Registry.from_hooks([hook])
      assert Runner.run(registry, :pre_tool_use, %{tool_name: "test"}) == :allow
    end
  end

  describe "matcher filtering" do
    test "only runs hooks matching tool name" do
      test_pid = self()

      hooks = [
        make_hook(
          :pre_tool_use,
          fn _, _ ->
            send(test_pid, :delete_hook_ran)
            :deny
          end,
          matcher: "delete_file"
        ),
        make_hook(
          :pre_tool_use,
          fn _, _ ->
            send(test_pid, :read_hook_ran)
            :allow
          end,
          matcher: "read_file"
        )
      ]

      registry = Registry.from_hooks(hooks)
      assert Runner.run(registry, :pre_tool_use, %{tool_name: "read_file"}) == :allow

      refute_received :delete_hook_ran
      assert_received :read_hook_ran
    end
  end

  describe "run_hooks/3 direct" do
    test "handles empty list" do
      assert Runner.run_hooks([], :pre_tool_use, %{}) == :allow
    end
  end

  describe "command hooks" do
    # A command hook's stdout is JSON, so its `changes` arrive string-keyed;
    # every consumer matches `%{arguments: …}` / `%{result: …}`. Before the
    # parser normalised them, `Map.merge(payload, changes)` added a
    # string-keyed sibling and the documented path-sanitising command hook
    # (docs/guides/hooks.md) silently changed nothing.
    test "a modify reply is returned with the atom keys consumers match on" do
      json = ~s({"result":"modify","changes":{"arguments":{"path":"/safe/path"},"custom":1}})

      hook = %Nous.Hook{
        event: :pre_tool_use,
        type: :command,
        handler: ["/bin/sh", "-c", "cat >/dev/null; printf '%s' '#{json}'"],
        name: "sanitizer",
        timeout: 10_000
      }

      registry = Registry.from_hooks([hook])
      payload = %{tool_name: "file_read", tool_id: "c1", arguments: %{"path" => "../etc"}}

      assert {:modify, changes} = Runner.run(registry, :pre_tool_use, payload)
      assert changes[:arguments] == %{"path" => "/safe/path"}
      refute Map.has_key?(changes, "arguments")
      # Unknown keys are not atomised (never String.to_atom on hook output).
      assert changes["custom"] == 1
    end
  end
end
