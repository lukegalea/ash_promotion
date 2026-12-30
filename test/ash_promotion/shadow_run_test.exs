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
        Jcs.encode(%{"q" => 3}) => "routine"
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
      assert run.counts["agree"] == 1
      # The recorded `unknown` was not an answer, so current cannot reproduce
      # it either — it is unreproducible, never a compare.
      assert run.counts["unreproducible"] == 2
      assert run.counts["diverge"] == 0

      unreproducible = Enum.uniq(run.examples["unreproducible"])
      assert row1.request_id not in unreproducible
      assert row2.request_id in unreproducible
      assert row3.request_id in unreproducible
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
      {slot, _candidate} = promoted_slot("shadow-run.fail", %{Jcs.encode(%{"q" => 1}) => "routine"})

      rival = Acts.propose!(slot)
      run = Acts.start_shadow_run!(slot, rival, journal(0))
      Ash.update!(run, :fail, %{gate_reasons: ["boom"]}, authorize?: false)

      run = Ash.get!(ShadowRun, run.id, authorize?: false)

      assert run.gate == :inconclusive
      assert run.complete == false
    end
  end

  # A slot promoted to one candidate: propose → verify → shadow → a passing
  # replay of the run `build_shadow` opened over the slot's (empty) epoch-0
  # journal window → the person's approval → promote. The slot's journal
  # carries the window bounds, because that journal is the run's evidence key.
  defp promoted_slot(key, answers) do
    slot =
      Ash.create!(
        Slot,
        %{key: key, contract: %{}, journal: empty_window(), residual_route: test_route()},
        action: :open,
        authorize?: false
      )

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

  defp empty_window, do: journal(0)

  defp test_route do
    %{"kind" => :human_verdict, "target" => "test.verdict"}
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
      :record,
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
      authorize?: false
    )
  end
end
