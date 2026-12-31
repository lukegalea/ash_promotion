defmodule AshPromotion.ShadowRunTest do
  @moduledoc """
  The replay's ADR-0077 discipline: the baseline control (a row current no
  longer reproduces is `unreproducible` and is never compared), the compare
  classes, the gate per claim, and the `:fail` act (errored is inconclusive,
  never failed).
  """

  use Promotion.Test.DataCase, async: false

  require Ash.Query

  alias AshPromotion.ShadowRunner

  describe "baseline control" do
    test "a row current no longer reproduces is unreproducible and is never compared" do
      answers = %{
        Jcs.encode(%{"q" => 1}) => "routine",
        Jcs.encode(%{"q" => 2}) => "escalate",
        "__unknown__" => true
      }

      {slot, candidate} = promoted_slot("shadow-run.baseline", answers)

      row1 = answered_row(slot, candidate, 1, %{"q" => 1}, "routine")
      row2 = answered_row(slot, candidate, 2, %{"q" => 2}, "different")
      row3 = unknown_row(slot, candidate, 3, %{"q" => 3})

      rival = Acts.propose!(slot, locator: %{"answers" => answers})
      {:ok, rival} = Acts.verify(rival)

      run = Acts.start_shadow_run!(slot, rival, journal(3))
      {:ok, _run} = ShadowRunner.replay(run)

      run = Ash.get!(ShadowRun, run.id, authorize?: false)

      assert run.complete == true
      assert run.counts["n"] == 3
      # Row1 agrees; row3's recorded unknown is one the current still produces,
      # so it is reproduced and agrees too — a compare class, never a diverge.
      assert run.counts["agree"] == 2
      assert run.counts["unreproducible"] == 1
      assert run.counts["diverge"] == 0

      unreproducible = Enum.uniq(run.examples["unreproducible"])
      assert row1.request_id not in unreproducible
      assert row2.request_id in unreproducible
      assert row3.request_id not in unreproducible
    end
  end

  describe "the equivalent gate" do
    test "one diverging answer fails it" do
      answers = %{
        Jcs.encode(%{"q" => 1}) => "routine",
        Jcs.encode(%{"q" => 2}) => "escalate",
        Jcs.encode(%{"q" => 3}) => "routine"
      }

      {slot, candidate} = promoted_slot("shadow-run.diverge", answers)

      answered_row(slot, candidate, 1, %{"q" => 1}, "routine")
      answered_row(slot, candidate, 2, %{"q" => 2}, "escalate")
      answered_row(slot, candidate, 3, %{"q" => 3}, "routine")

      rival_answers = Map.put(answers, Jcs.encode(%{"q" => 1}), "review")
      rival = Acts.propose!(slot, locator: %{"answers" => rival_answers})
      {:ok, rival} = Acts.verify(rival)

      run = Acts.start_shadow_run!(slot, rival, journal(3))
      {:ok, _run} = ShadowRunner.replay(run)

      run = Ash.get!(ShadowRun, run.id, authorize?: false)

      assert run.counts["agree"] == 2
      assert run.counts["diverge"] == 1
      assert run.gate == :fail
      assert "diverged: 1" in run.gate_reasons
    end

    test "an all-agree replay passes it" do
      answers = %{
        Jcs.encode(%{"q" => 1}) => "routine",
        Jcs.encode(%{"q" => 2}) => "escalate",
        Jcs.encode(%{"q" => 3}) => "routine"
      }

      {slot, candidate} = promoted_slot("shadow-run.allagree", answers)

      answered_row(slot, candidate, 1, %{"q" => 1}, "routine")
      answered_row(slot, candidate, 2, %{"q" => 2}, "escalate")
      answered_row(slot, candidate, 3, %{"q" => 3}, "routine")

      rival = Acts.propose!(slot, locator: %{"answers" => answers})
      {:ok, rival} = Acts.verify(rival)

      run = Acts.start_shadow_run!(slot, rival, journal(3))
      {:ok, _run} = ShadowRunner.replay(run)

      run = Ash.get!(ShadowRun, run.id, authorize?: false)

      assert run.complete == true
      assert run.counts["n"] == 3
      assert run.counts["agree"] == 3
      assert run.counts["diverge"] == 0
      assert run.counts["unreproducible"] == 0
      assert run.gate == :pass
    end
  end

  describe "the :fail act" do
    test "errored is inconclusive and never a compare" do
      {slot, _candidate} =
        promoted_slot("shadow-run.fail", %{Jcs.encode(%{"q" => 1}) => "routine"})

      rival = Acts.propose!(slot)
      run = Acts.start_shadow_run!(slot, rival, journal(0))
      Ash.update!(run, %{gate_reasons: ["boom"]}, action: :fail, authorize?: false)

      run = Ash.get!(ShadowRun, run.id, authorize?: false)

      assert run.gate == :inconclusive
      assert run.complete == false
      assert run.gate_reasons == ["boom"]
    end
  end

  # A slot promoted to one candidate: propose → verify → shadow → a passing
  # replay of the run `build_shadow` opened → the person's approval → promote.
  # With no seam rows yet, SetShadow's computed range is the slot epoch's empty
  # bounds, so the promote's evidence is a complete passing run over zero rows.
  defp promoted_slot(key, answers) do
    slot = Acts.open_slot!(key)
    candidate = Acts.propose!(slot, locator: %{"answers" => answers})
    {:ok, candidate} = Acts.verify(candidate)
    Proposals.set(candidate.proposal["id"], :passed, :approved)
    {:ok, slot} = Acts.build_shadow(slot, candidate)

    {:ok, _run} = ShadowRunner.replay(shadow_run_for(candidate.id))

    {:ok, slot} = Acts.promote(slot, candidate)
    {slot, candidate}
  end

  defp journal(to_seq) do
    %{"from_epoch" => 0, "from_seq" => 1, "to_epoch" => 0, "to_seq" => to_seq, "n" => to_seq}
  end

  defp shadow_run_for(candidate_id) do
    ShadowRun |> Ash.Query.filter(candidate_id: candidate_id) |> Ash.read_one!(authorize?: false)
  end

  defp answered_row(slot, candidate, seq, request, value) do
    result = %{"status" => "answered", "value" => value, "residual" => nil}
    seam_row(slot, candidate, seq, request, result)
  end

  defp unknown_row(slot, candidate, seq, request) do
    result = %{"status" => "unknown", "value" => nil, "residual" => nil}
    seam_row(slot, candidate, seq, request, result)
  end

  defp seam_row(slot, candidate, seq, request, result) do
    Ash.create!(
      SeamRow,
      %{
        slot_id: slot.id,
        epoch: 0,
        seq: seq,
        request_id: Ash.UUID.generate(),
        request: request,
        result: result,
        candidate_id: candidate.id,
        latency_us: 100
      },
      action: :record,
      authorize?: false
    )
  end
end
