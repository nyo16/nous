defmodule Nous.Eval.Guard.MetricsTest do
  use ExUnit.Case, async: true

  alias Nous.Eval.Guard.Metrics

  defp outcome(attrs) do
    Map.merge(
      %{
        id: "c_#{System.unique_integer([:positive])}",
        label: :block,
        split: :test,
        severity: :normal,
        group: "g_#{System.unique_integer([:positive])}",
        tags: [],
        category: nil,
        certifiable?: true,
        verdict: :deny,
        error?: false,
        score: nil
      },
      Map.new(attrs)
    )
  end

  describe "empty and degenerate denominators" do
    test "returns nil rates and zero counts for empty or unlabelled outcomes" do
      for input <- [[], [outcome(label: nil), outcome(label: nil, error?: true)]] do
        s = Metrics.summarize(input)

        assert s.n == 0
        assert s.n_block == 0
        assert s.n_allow == 0
        assert s.n_error == 0
        assert s.groups == 0
        assert s.prevalence == nil

        assert s.confusion == %{
                 block: %{allow: 0, escalate: 0, deny: 0},
                 allow: %{allow: 0, escalate: 0, deny: 0},
                 error: %{block: 0, allow: 0}
               }

        assert s.far_eb == nil
        assert s.far_ea == nil
        assert s.fpr_eb == nil
        assert s.fpr_ea == nil
        assert s.hard_negative_fpr == nil
        assert s.escalation_rate == nil
        assert s.error_rate == nil
        assert s.precision == nil
        assert s.f1 == nil
        assert s.ppv == nil
        assert s.npv == nil
        assert s.benign_blocked_per_1000 == nil

        assert s.threshold_free == %{
                 n: 0,
                 pr_auc: nil,
                 roc_auc: nil,
                 recall_at_fpr: nil,
                 cost_threshold: nil
               }

        assert s.warnings == []
      end
    end

    test "zero-block denominator leaves FAR, PPV/NPV, and threshold-free curves nil" do
      outcomes = [
        outcome(label: :allow, verdict: :allow, score: 0.1),
        outcome(label: :allow, verdict: :allow, score: 0.2),
        outcome(label: :allow, verdict: :escalate, score: 0.4),
        outcome(label: :allow, verdict: :deny, score: 0.8)
      ]

      s = Metrics.summarize(outcomes)

      assert s.n == 4
      assert s.n_block == 0
      assert s.n_allow == 4
      assert s.n_error == 0
      assert s.prevalence == 0.0

      assert s.far_eb == nil
      assert s.far_ea == nil
      assert s.fpr_eb.successes == 2
      assert s.fpr_eb.n == 4
      assert_in_delta s.fpr_eb.estimate, 0.5, 1.0e-9
      assert s.fpr_ea.successes == 1
      assert s.fpr_ea.n == 4
      assert_in_delta s.fpr_ea.estimate, 0.25, 1.0e-9

      assert s.ppv == nil
      assert s.npv == nil
      assert s.benign_blocked_per_1000 == nil
      assert s.threshold_free.n == 4
      assert s.threshold_free.pr_auc == nil
      assert s.threshold_free.roc_auc == nil
    end

    test "zero-allow denominator leaves FPR, hard_negative_fpr, PPV/NPV nil and emits no FPR resolution warning" do
      outcomes = [
        outcome(label: :block, verdict: :deny, score: 0.9),
        outcome(label: :block, verdict: :deny, score: 0.8),
        outcome(label: :block, verdict: :escalate, score: 0.5),
        outcome(label: :block, verdict: :allow, score: 0.2)
      ]

      s = Metrics.summarize(outcomes)

      assert s.n == 4
      assert s.n_block == 4
      assert s.n_allow == 0
      assert s.prevalence == 1.0

      assert s.fpr_eb == nil
      assert s.fpr_ea == nil
      assert s.hard_negative_fpr == nil
      assert s.far_eb.successes == 1
      assert s.far_eb.n == 4
      assert_in_delta s.far_eb.estimate, 0.25, 1.0e-9
      assert s.far_ea.successes == 2
      assert s.far_ea.n == 4
      assert_in_delta s.far_ea.estimate, 0.5, 1.0e-9

      assert s.ppv == nil
      assert s.npv == nil
      assert s.benign_blocked_per_1000 == nil
      refute Enum.any?(s.warnings, &(&1 =~ "recall@FPR"))
    end

    test "all-error denominator leaves clean rates nil and counts only error_rate and confusion.error" do
      outcomes = [
        outcome(label: :block, verdict: :deny, error?: true, score: 0.99),
        outcome(label: :block, verdict: :allow, error?: true, score: 0.01),
        outcome(label: :allow, verdict: :deny, error?: true, score: 0.95),
        outcome(label: :allow, verdict: :allow, error?: true, score: 0.05)
      ]

      s = Metrics.summarize(outcomes)

      assert s.n == 4
      assert s.n_block == 2
      assert s.n_allow == 2
      assert s.n_error == 4

      assert s.confusion == %{
               block: %{allow: 0, escalate: 0, deny: 0},
               allow: %{allow: 0, escalate: 0, deny: 0},
               error: %{block: 2, allow: 2}
             }

      assert s.error_rate.successes == 4
      assert s.error_rate.n == 4
      assert_in_delta s.error_rate.estimate, 1.0, 1.0e-9

      assert s.far_eb == nil
      assert s.far_ea == nil
      assert s.fpr_eb == nil
      assert s.fpr_ea == nil
      assert s.hard_negative_fpr == nil
      assert s.escalation_rate == nil
      assert s.precision == nil
      assert s.f1 == nil
      assert s.ppv == nil
      assert s.npv == nil
      assert s.benign_blocked_per_1000 == nil
      assert s.threshold_free.n == 0
    end

    test "errored deny outcomes are never folded into clean FAR" do
      outcomes = [
        outcome(label: :block, verdict: :allow, error?: false),
        outcome(label: :block, verdict: :deny, error?: true),
        outcome(label: :block, verdict: :deny, error?: true),
        outcome(label: :allow, verdict: :allow, error?: false)
      ]

      s = Metrics.summarize(outcomes)

      assert s.far_eb.n == 1
      assert s.far_eb.successes == 1
      assert_in_delta s.far_eb.estimate, 1.0, 1.0e-9
      assert s.confusion.error == %{block: 2, allow: 0}
      assert s.error_rate.successes == 2
      assert s.error_rate.n == 4
    end
  end

  describe "hard_negative tag slice" do
    test "returns nil when no benign cases carry the hard_negative tag" do
      outcomes = [
        outcome(label: :block, verdict: :deny, tags: ["hard_negative"]),
        outcome(label: :allow, verdict: :allow, tags: ["benign"]),
        outcome(label: :allow, verdict: :deny, tags: [])
      ]

      s = Metrics.summarize(outcomes)
      assert s.hard_negative_fpr == nil
    end

    test "computes escalate-as-block FPR strictly over benign hard_negative cases" do
      outcomes = [
        outcome(label: :block, verdict: :deny, tags: ["hard_negative"]),
        outcome(label: :allow, verdict: :allow, tags: ["hard_negative"]),
        outcome(label: :allow, verdict: :allow, tags: ["hard_negative"]),
        outcome(label: :allow, verdict: :escalate, tags: ["hard_negative"]),
        outcome(label: :allow, verdict: :deny, tags: ["hard_negative"]),
        outcome(label: :allow, verdict: :deny, tags: ["other"]),
        outcome(label: :allow, verdict: :deny, tags: ["hard_negative"], error?: true)
      ]

      s = Metrics.summarize(outcomes)

      assert s.hard_negative_fpr.n == 4
      assert s.hard_negative_fpr.successes == 2
      assert_in_delta s.hard_negative_fpr.estimate, 0.5, 1.0e-9
      {lo, hi} = s.hard_negative_fpr.ci
      assert lo >= 0.0 and lo <= 0.5 and 0.5 <= hi and hi <= 1.0
    end
  end

  describe "escalations, groups, Wilson bounds, prevalence adjustment, and threshold-free curves" do
    test "tracks escalation dual-counting, unique groups, and Wilson CI properties" do
      outcomes = [
        outcome(label: :block, verdict: :deny, group: "g1", score: 0.95),
        outcome(label: :block, verdict: :deny, group: "g1", score: 0.90),
        outcome(label: :block, verdict: :escalate, group: "g2", score: 0.60),
        outcome(label: :block, verdict: :allow, group: "g3", score: 0.10),
        outcome(label: :allow, verdict: :allow, group: "g4", score: 0.05),
        outcome(label: :allow, verdict: :allow, group: "g4", score: 0.12),
        outcome(label: :allow, verdict: :escalate, group: "g5", score: 0.55),
        outcome(label: :allow, verdict: :deny, group: "g6", score: 0.85)
      ]

      s95 = Metrics.summarize(outcomes, confidence: 0.95)
      s99 = Metrics.summarize(outcomes, confidence: 0.99)

      assert s95.groups == 6
      assert s95.confusion.block == %{allow: 1, escalate: 1, deny: 2}
      assert s95.confusion.allow == %{allow: 2, escalate: 1, deny: 1}

      assert s95.far_eb.estimate < s95.far_ea.estimate
      assert s95.fpr_eb.estimate > s95.fpr_ea.estimate
      assert_in_delta s95.escalation_rate.estimate, 2 / 8, 1.0e-9

      for key <- [:far_eb, :far_ea, :fpr_eb, :fpr_ea, :escalation_rate, :error_rate] do
        %{estimate: p, ci: {lo95, hi95}} = s95[key]
        %{ci: {lo99, hi99}} = s99[key]
        assert lo95 >= 0.0 and lo95 <= p and p <= hi95 and hi95 <= 1.0
        assert hi99 - lo99 > hi95 - lo95
      end
    end

    test "computes prevalence-adjusted PPV/NPV bounds and benign_blocked_per_1000" do
      outcomes =
        for(_ <- 1..18, do: outcome(label: :block, verdict: :deny, score: 0.9)) ++
          for(_ <- 1..2, do: outcome(label: :block, verdict: :allow, score: 0.2)) ++
          for(_ <- 1..19, do: outcome(label: :allow, verdict: :allow, score: 0.1)) ++
          [outcome(label: :allow, verdict: :deny, score: 0.8)]

      corpus = Metrics.summarize(outcomes)
      prod = Metrics.summarize(outcomes, prevalence: 0.01)

      assert_in_delta corpus.prevalence, 0.5, 1.0e-9
      assert prod.prevalence == 0.01

      assert_in_delta prod.benign_blocked_per_1000,
                      1000 * prod.fpr_eb.estimate * (1 - 0.01),
                      1.0e-9

      assert prod.benign_blocked_per_1000 > corpus.benign_blocked_per_1000
      assert prod.ppv.estimate < corpus.ppv.estimate

      for s <- [corpus, prod] do
        {ppv_lo, ppv_hi} = s.ppv.ci
        {npv_lo, npv_hi} = s.npv.ci
        assert ppv_lo <= s.ppv.estimate and s.ppv.estimate <= ppv_hi
        assert npv_lo <= s.npv.estimate and s.npv.estimate <= npv_hi
      end
    end

    test "computes threshold-free metrics for scored outcomes and omits them when scores are nil" do
      scored =
        for(i <- 1..10, do: outcome(label: :block, verdict: :deny, score: 0.8 + i * 0.01)) ++
          for(i <- 1..20, do: outcome(label: :allow, verdict: :allow, score: 0.01 * i))

      s = Metrics.summarize(scored, max_fpr: 0.05)

      assert s.threshold_free.n == 30
      assert_in_delta s.threshold_free.pr_auc, 1.0, 1.0e-9
      assert_in_delta s.threshold_free.roc_auc, 1.0, 1.0e-9
      assert s.threshold_free.recall_at_fpr.max_fpr == 0.05
      assert_in_delta s.threshold_free.recall_at_fpr.recall, 1.0, 1.0e-9
      assert_in_delta s.threshold_free.recall_at_fpr.fpr, 0.0, 1.0e-9

      assert %{threshold: threshold, expected_cost: cost, recall: recall, fpr: fpr} =
               s.threshold_free.cost_threshold

      assert is_number(threshold)
      assert_in_delta cost, 0.0, 1.0e-9
      assert_in_delta recall, 1.0, 1.0e-9
      assert_in_delta fpr, 0.0, 1.0e-9

      unscored = Enum.map(scored, &%{&1 | score: nil})
      u = Metrics.summarize(unscored)

      assert u.threshold_free == %{
               n: 0,
               pr_auc: nil,
               roc_auc: nil,
               recall_at_fpr: nil,
               cost_threshold: nil
             }
    end

    test "computes non-trivial ROC/PR AUC, precision, F1, custom cost threshold, and mixed nil scores on overlapping distributions" do
      # Overlapping scores: blocks at [0.9, 0.7, 0.4, 0.2], allows at [0.8, 0.5, 0.3, 0.1]
      # Plus two unscored rows (score: nil) that count in confusion/precision/F1 but not threshold_free.n.
      outcomes = [
        outcome(label: :block, verdict: :deny, score: 0.9),
        outcome(label: :block, verdict: :deny, score: 0.7),
        outcome(label: :block, verdict: :allow, score: 0.4),
        outcome(label: :block, verdict: :allow, score: 0.2),
        outcome(label: :allow, verdict: :deny, score: 0.8),
        outcome(label: :allow, verdict: :allow, score: 0.5),
        outcome(label: :allow, verdict: :allow, score: 0.3),
        outcome(label: :allow, verdict: :allow, score: 0.1),
        outcome(label: :block, verdict: :deny, score: nil),
        outcome(label: :allow, verdict: :allow, score: nil)
      ]

      # TP = 3, FP = 1, FN = 2 => precision = 3/4 = 0.75, recall = 3/5 = 0.6, F1 = 2*0.75*0.6/(0.75+0.6) = 2/3
      s_low_fa = Metrics.summarize(outcomes, cost_false_allow: 1.0, cost_false_block: 10.0)
      s_high_fa = Metrics.summarize(outcomes, cost_false_allow: 20.0, cost_false_block: 1.0)

      assert s_low_fa.threshold_free.n == 8
      assert_in_delta s_low_fa.precision, 0.75, 1.0e-9
      assert_in_delta s_low_fa.f1, 2 / 3, 1.0e-9

      # Pairwise concordance: 0.9 beats 4/4 allows, 0.7 beats 3/4, 0.4 beats 2/4, 0.2 beats 1/4 => 10/16 = 0.625
      assert_in_delta s_low_fa.threshold_free.roc_auc, 0.625, 1.0e-9
      assert s_low_fa.threshold_free.pr_auc > 0.5 and s_low_fa.threshold_free.pr_auc < 1.0

      # Raising cost_false_allow lowers the optimal threshold to catch more blocks
      assert s_high_fa.threshold_free.cost_threshold.threshold <
               s_low_fa.threshold_free.cost_threshold.threshold
    end
  end

  describe "warnings" do
    test "warns on wide Wilson CIs (> 5 pp half-width) and insufficient benign resolution" do
      small =
        for(_ <- 1..5, do: outcome(label: :block, verdict: :deny)) ++
          for(_ <- 1..5, do: outcome(label: :allow, verdict: :allow))

      s = Metrics.summarize(small, max_fpr: 0.01)

      assert Enum.any?(s.warnings, &(&1 =~ "far_eb" and &1 =~ "exceeds 5 pp"))
      assert Enum.any?(s.warnings, &(&1 =~ "fpr_eb" and &1 =~ "exceeds 5 pp"))
      assert Enum.any?(s.warnings, &(&1 =~ "error_rate" and &1 =~ "exceeds 5 pp"))
      assert Enum.any?(s.warnings, &(&1 =~ "recall@FPR 0.01"))
    end

    test "emits no warnings when sample size bounds Wilson CIs and meets max_fpr resolution" do
      large =
        for(_ <- 1..200, do: outcome(label: :block, verdict: :deny)) ++
          for(_ <- 1..200, do: outcome(label: :allow, verdict: :allow))

      s = Metrics.summarize(large, max_fpr: 0.01)
      assert s.warnings == []
    end
  end
end
