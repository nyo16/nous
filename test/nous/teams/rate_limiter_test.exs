defmodule Nous.Teams.RateLimiterTest do
  use ExUnit.Case, async: true

  alias Nous.Teams.RateLimiter

  setup do
    team_id = "rl_test_#{System.unique_integer([:positive])}"
    %{team_id: team_id}
  end

  describe "basic operation" do
    test "acquire succeeds with no limits and returns a reservation ref", %{team_id: team_id} do
      {:ok, pid} = start_supervised({RateLimiter, team_id: team_id})
      assert {:ok, ref} = RateLimiter.acquire(pid, "alice", 1000)
      assert is_reference(ref)
    end

    test "get_status returns infinity budget when no budget set", %{team_id: team_id} do
      {:ok, pid} = start_supervised({RateLimiter, team_id: team_id})
      status = RateLimiter.get_status(pid)

      assert status.budget_remaining == :infinity
      assert status.agents == %{}
    end
  end

  describe "budget enforcement" do
    test "acquire fails when team budget exceeded", %{team_id: team_id} do
      {:ok, pid} = start_supervised({RateLimiter, team_id: team_id, budget: 1.0})

      # Record usage that exceeds budget. record_usage is a cast and acquire is
      # a call — the call is FIFO-ordered after the cast, so no sleep is needed.
      RateLimiter.record_usage(pid, "alice", %{tokens: 1000, cost: 1.5, requests: 1})

      assert {:error, :budget_exceeded} = RateLimiter.acquire(pid, "alice", 100)
    end

    test "acquire fails when per-agent budget exceeded", %{team_id: team_id} do
      {:ok, pid} =
        start_supervised({RateLimiter, team_id: team_id, budget: 100.0, per_agent_budget: 1.0})

      RateLimiter.record_usage(pid, "alice", %{tokens: 500, cost: 1.5, requests: 1})

      assert {:error, :budget_exceeded} = RateLimiter.acquire(pid, "alice", 100)
    end

    test "different agents have separate per-agent budgets", %{team_id: team_id} do
      {:ok, pid} =
        start_supervised({RateLimiter, team_id: team_id, budget: 100.0, per_agent_budget: 2.0})

      RateLimiter.record_usage(pid, "alice", %{tokens: 500, cost: 1.5, requests: 1})

      # Alice is under per-agent budget, bob has no usage
      assert {:ok, _ref_a} = RateLimiter.acquire(pid, "alice", 100)
      assert {:ok, _ref_b} = RateLimiter.acquire(pid, "bob", 100)
    end
  end

  describe "record_usage and get_status" do
    test "record_usage tracks per-agent usage", %{team_id: team_id} do
      {:ok, pid} = start_supervised({RateLimiter, team_id: team_id, budget: 100.0})

      RateLimiter.record_usage(pid, "alice", %{tokens: 500, cost: 0.5, requests: 1})
      RateLimiter.record_usage(pid, "bob", %{tokens: 300, cost: 0.3, requests: 2})

      status = RateLimiter.get_status(pid)
      assert_in_delta status.budget_remaining, 99.2, 0.01

      assert status.agents["alice"].tokens == 500
      assert status.agents["alice"].cost == 0.5
      assert status.agents["bob"].tokens == 300
      assert status.agents["bob"].requests == 2
    end

    test "record_usage accumulates for same agent", %{team_id: team_id} do
      {:ok, pid} = start_supervised({RateLimiter, team_id: team_id, budget: 100.0})

      RateLimiter.record_usage(pid, "alice", %{tokens: 100, cost: 0.1, requests: 1})
      RateLimiter.record_usage(pid, "alice", %{tokens: 200, cost: 0.2, requests: 1})

      status = RateLimiter.get_status(pid)
      assert status.agents["alice"].tokens == 300
      assert_in_delta status.agents["alice"].cost, 0.3, 0.01
      assert status.agents["alice"].requests == 2
    end
  end

  describe "rate limiting" do
    test "acquire fails when RPM exceeded", %{team_id: team_id} do
      {:ok, pid} = start_supervised({RateLimiter, team_id: team_id, rpm: 2})

      # Record 2 requests within the window
      RateLimiter.record_usage(pid, "alice", %{tokens: 100, cost: 0.0, requests: 1})
      RateLimiter.record_usage(pid, "alice", %{tokens: 100, cost: 0.0, requests: 1})

      assert {:error, :rate_limited} = RateLimiter.acquire(pid, "alice", 100)
    end

    test "acquire fails when TPM exceeded", %{team_id: team_id} do
      {:ok, pid} = start_supervised({RateLimiter, team_id: team_id, tpm: 500})

      RateLimiter.record_usage(pid, "alice", %{tokens: 400, cost: 0.0, requests: 1})

      # Trying to acquire 200 tokens when 400 already used, limit is 500
      assert {:error, :rate_limited} = RateLimiter.acquire(pid, "alice", 200)
    end

    test "acquire succeeds within rate limits", %{team_id: team_id} do
      {:ok, pid} = start_supervised({RateLimiter, team_id: team_id, rpm: 10, tpm: 10_000})

      RateLimiter.record_usage(pid, "alice", %{tokens: 100, cost: 0.0, requests: 1})

      assert {:ok, _ref} = RateLimiter.acquire(pid, "alice", 100)
    end
  end

  # ===========================================================================
  # M-9: Reservation-based atomicity tests
  # ===========================================================================

  describe "reservation atomicity (M-9)" do
    test "concurrent acquires near the budget cap are race-safe", %{team_id: team_id} do
      # 5 concurrent acquires of 1 USD each against a 3 USD budget. Without
      # reservations, all 5 would see "budget remaining" before any cost
      # was recorded (cost is unknown until response). Tokens DO get
      # reserved up-front, so reserving 5 tokens against tpm:5 should
      # cap concurrent acquires at 5 — but the budget angle here uses
      # cost which acquire doesn't pre-deduct. To exercise the fix we
      # use TPM (which IS reserved): tpm: 5 with 5 parallel acquires of
      # 1 token each = exactly the cap; a 6th must fail.
      {:ok, pid} = start_supervised({RateLimiter, team_id: team_id, tpm: 5})

      results =
        1..6
        |> Enum.map(fn _ ->
          Task.async(fn -> RateLimiter.acquire(pid, "alice", 1) end)
        end)
        |> Task.await_many()

      successes = Enum.count(results, &match?({:ok, _ref}, &1))
      rate_limited = Enum.count(results, &match?({:error, :rate_limited}, &1))

      # Exactly 5 of 6 succeed; the 6th is rate-limited. Without atomic
      # reservations all 6 could have succeeded.
      assert successes == 5
      assert rate_limited == 1
    end

    test "release/2 refunds a reservation", %{team_id: team_id} do
      {:ok, pid} = start_supervised({RateLimiter, team_id: team_id, tpm: 100})

      {:ok, ref} = RateLimiter.acquire(pid, "alice", 80)

      # Acquiring 30 more should fail: 80 reserved + 30 = 110 > 100.
      assert {:error, :rate_limited} = RateLimiter.acquire(pid, "alice", 30)

      RateLimiter.release(pid, ref)

      # After release, acquire should succeed.
      assert {:ok, _ref} = RateLimiter.acquire(pid, "alice", 30)
    end

    test "record_usage with :reservation reconciles to actual tokens", %{team_id: team_id} do
      {:ok, pid} = start_supervised({RateLimiter, team_id: team_id, tpm: 200})

      {:ok, ref} = RateLimiter.acquire(pid, "alice", 150)

      # Reconcile to actual = 50 (much less than 150 estimate)
      RateLimiter.record_usage(pid, "alice", %{
        tokens: 50,
        cost: 0.001,
        requests: 1,
        reservation: ref
      })

      # 50 tokens used + remaining headroom = 150. Acquire 100 should fit.
      assert {:ok, _ref} = RateLimiter.acquire(pid, "alice", 100)
    end

    test "record_usage without :reservation is post-hoc (legacy)", %{team_id: team_id} do
      {:ok, pid} = start_supervised({RateLimiter, team_id: team_id, budget: 100.0})

      # No acquire — just record. This is the legacy pattern; it must
      # keep working for callers that don't go through acquire.
      RateLimiter.record_usage(pid, "alice", %{tokens: 500, cost: 0.5, requests: 1})

      status = RateLimiter.get_status(pid)
      assert status.agents["alice"].tokens == 500
      assert_in_delta status.agents["alice"].cost, 0.5, 0.01
      assert status.open_reservations == 0
    end

    test "open_reservations exposed via get_status", %{team_id: team_id} do
      {:ok, pid} = start_supervised({RateLimiter, team_id: team_id})

      {:ok, _ref1} = RateLimiter.acquire(pid, "alice", 100)
      {:ok, _ref2} = RateLimiter.acquire(pid, "bob", 100)

      assert RateLimiter.get_status(pid).open_reservations == 2
    end

    test "expiry refunds only open reservations across out-of-order settlements", %{
      team_id: team_id
    } do
      {:ok, pid} =
        start_supervised({RateLimiter, team_id: team_id, tpm: 100, reservation_ttl_ms: 30_000})

      {:ok, first} = RateLimiter.acquire(pid, "alice", 20)
      {:ok, settled} = RateLimiter.acquire(pid, "bob", 20)
      {:ok, released} = RateLimiter.acquire(pid, "carol", 20)
      {:ok, second} = RateLimiter.acquire(pid, "dan", 20)
      {:ok, _live} = RateLimiter.acquire(pid, "eve", 20)
      RateLimiter.record_usage(pid, "bob", %{tokens: 10, reservation: settled})
      RateLimiter.release(pid, released)

      assert {:error, :rate_limited} = RateLimiter.acquire(pid, "alice", 70)

      :sys.replace_state(pid, fn state ->
        expired = System.monotonic_time(:millisecond) - 40_000

        Enum.reduce([first, second], state, fn ref, acc ->
          update_in(acc, [:reservations, ref], &put_elem(&1, 3, expired))
        end)
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, _} = RateLimiter.acquire(pid, "alice", 70)
          assert {:error, :rate_limited} = RateLimiter.acquire(pid, "bob", 1)
        end)

      assert log =~ "expired"
      status = RateLimiter.get_status(pid)
      assert status.open_reservations == 2
      assert status.agents["alice"].tokens == 70
      assert status.agents["bob"].tokens == 10
      assert status.agents["carol"].tokens == 0
      assert status.agents["dan"].tokens == 0
      assert status.agents["eve"].tokens == 20
    end
  end

  # ===========================================================================
  # Phase 3: running window-total counters (replacing per-acquire full folds)
  # ===========================================================================

  describe "window counter invariant" do
    test "running totals always equal a full fold of the window", %{team_id: team_id} do
      {:ok, pid} =
        start_supervised({RateLimiter, team_id: team_id, rpm: 1000, tpm: 1_000_000})

      assert_window_invariant(pid)

      {:ok, ref1} = RateLimiter.acquire(pid, "alice", 1000)
      assert_window_invariant(pid)

      {:ok, ref2} = RateLimiter.acquire(pid, "bob", 500)
      assert_window_invariant(pid)

      # Reconcile alice (actual 600 < estimate 1000 → negative token delta).
      RateLimiter.record_usage(pid, "alice", %{tokens: 600, cost: 0.01, reservation: ref1})
      assert_window_invariant(pid)

      # Release bob (full refund → negative deltas).
      RateLimiter.release(pid, ref2)
      assert_window_invariant(pid)

      # Legacy post-hoc record.
      RateLimiter.record_usage(pid, "carol", %{tokens: 300, cost: 0.0, requests: 2})
      assert_window_invariant(pid)

      # Net: alice 600 tok / 1 req, bob 0 (acquired then released),
      # carol 300 tok / 2 req → 900 tokens, 3 requests.
      state = :sys.get_state(pid)
      assert state.window_tokens == 900
      assert state.window_requests == 3
    end

    test "prune subtracts expired entries from the running totals", %{team_id: team_id} do
      {:ok, pid} =
        start_supervised({RateLimiter, team_id: team_id, rpm: 1000, tpm: 1_000_000})

      {:ok, _} = RateLimiter.acquire(pid, "alice", 1000)

      # Inject an entry older than the 60s window, with matching counters.
      :sys.replace_state(pid, fn state ->
        old_ts = System.monotonic_time(:millisecond) - 120_000

        %{
          state
          | window: :queue.in_r({old_ts, 5000, 3}, state.window),
            window_tokens: state.window_tokens + 5000,
            window_requests: state.window_requests + 3
        }
      end)

      s1 = :sys.get_state(pid)
      assert s1.window_tokens == 6000
      assert s1.window_requests == 4

      # Any operation prunes: the expired entry is dropped and its totals
      # subtracted, leaving fresh alice (1000/1) + new bob (200/1).
      {:ok, _} = RateLimiter.acquire(pid, "bob", 200)
      s2 = :sys.get_state(pid)
      assert s2.window_tokens == 1200
      assert s2.window_requests == 2
      assert_window_invariant(pid)
    end
  end

  defp assert_window_invariant(pid) do
    state = :sys.get_state(pid)

    {req_sum, tok_sum} =
      :queue.fold(fn {_ts, tok, req}, {ra, ta} -> {ra + req, ta + tok} end, {0, 0}, state.window)

    assert state.window_requests == req_sum
    assert state.window_tokens == tok_sum
  end
end
