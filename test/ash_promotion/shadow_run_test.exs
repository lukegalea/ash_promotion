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

  describe "cases that were not compared" do
    test "an errored case makes the run inconclusive, however many agree" do
      answers = %{Jcs.encode(%{"q" => 1}) => "routine", Jcs.encode(%{"q" => 2}) => "escalate"}
      {slot, candidate} = promoted_slot("shadow-run.errored", answers)

      answered_row(slot, candidate, 1, %{"q" => 1}, "routine")
      answered_row(slot, candidate, 2, %{"q" => 2}, "escalate")

      # No answer and no "__unknown__": the scripted decoder errors on q = 2.
      run = replay_rival(slot, Map.take(answers, [Jcs.encode(%{"q" => 1})]), journal(2))

      assert run.counts["agree"] == 1
      assert run.counts["errored"] == 1
      assert run.gate == :inconclusive
      assert "errored: 1 (never compared)" in run.gate_reasons
    end

    test "a divergence still fails a run that also errored" do
      answers = %{Jcs.encode(%{"q" => 1}) => "routine", Jcs.encode(%{"q" => 2}) => "escalate"}
      {slot, candidate} = promoted_slot("shadow-run.errored-diverged", answers)

      answered_row(slot, candidate, 1, %{"q" => 1}, "routine")
      answered_row(slot, candidate, 2, %{"q" => 2}, "escalate")

      run = replay_rival(slot, %{Jcs.encode(%{"q" => 1}) => "review"}, journal(2))

      assert run.gate == :fail
    end

    test "an unknown where the current candidate answered fails it" do
      answers = %{Jcs.encode(%{"q" => 1}) => "routine", Jcs.encode(%{"q" => 2}) => "escalate"}
      {slot, candidate} = promoted_slot("shadow-run.unknown", answers)

      answered_row(slot, candidate, 1, %{"q" => 1}, "routine")
      answered_row(slot, candidate, 2, %{"q" => 2}, "escalate")

      rival = %{Jcs.encode(%{"q" => 1}) => "routine", "__unknown__" => true}
      run = replay_rival(slot, rival, journal(2))

      assert run.counts["unknown_candidate"] == 1
      assert run.gate == :fail
      assert "unknown where the current candidate answered: 1" in run.gate_reasons
    end

    test "a journal none of whose rows reproduce does not pass" do
      answers = %{Jcs.encode(%{"q" => 1}) => "routine"}
      {slot, candidate} = promoted_slot("shadow-run.nothing-compared", answers)
      answered_row(slot, candidate, 1, %{"q" => 1}, "something else")

      run = replay_rival(slot, answers, journal(1))

      assert run.counts["unreproducible"] == 1
      assert run.gate == :fail
      assert "agreed: 0 of the 1 required" in run.gate_reasons
    end

    # Deliberate, and documented in the README: a new slot has no history, and
    # its first candidate has to be promotable.
    test "an empty journal passes with nothing compared" do
      {slot, _candidate} = promoted_slot("shadow-run.empty", %{"__unknown__" => true})

      run = replay_rival(slot, %{"__unknown__" => true}, journal(0))

      assert run.complete == true
      assert run.counts["n"] == 0
      assert run.gate == :pass
    end

    test "an empty journal fails once the acceptance states min_cases" do
      {slot, _candidate} = promoted_slot("shadow-run.empty-min", %{"__unknown__" => true})

      run =
        replay_rival(slot, %{"__unknown__" => true}, journal(0), acceptance: %{"min_cases" => 1})

      assert run.gate == :fail
      assert "agreed: 0 of the 1 required" in run.gate_reasons
    end
  end

  describe "the improves gate" do
    test "passes on the held-out verdict the candidate was stored with" do
      answers = %{Jcs.encode(%{"q" => 1}) => "routine"}
      {slot, candidate} = promoted_slot("shadow-run.improves", answers)
      answered_row(slot, candidate, 1, %{"q" => 1}, "routine")

      run =
        replay_rival(slot, answers, journal(1),
          claim: :improves,
          acceptance: %{"held_out" => %{"verdict" => "better"}, "min_cases" => 1}
        )

      assert run.gate == :pass
    end

    test "fails on a held-out verdict of worse, and on none" do
      answers = %{Jcs.encode(%{"q" => 1}) => "routine"}
      {slot, candidate} = promoted_slot("shadow-run.improves-not", answers)
      answered_row(slot, candidate, 1, %{"q" => 1}, "routine")

      for acceptance <- [%{"held_out" => %{"verdict" => "worse"}}, %{}] do
        run =
          replay_rival(slot, answers, journal(1), claim: :improves, acceptance: acceptance)

        assert run.gate == :fail
      end
    end
  end

  describe "a journal over more than one epoch" do
    test "is counted, replayed and read by :range in full" do
      slot = Acts.open_slot!("shadow-run.epochs")
      answers = Map.new(1..4, &{Jcs.encode(%{"q" => &1}), "routine"})
      candidate = Acts.propose!(slot, locator: %{"answers" => answers})
      {:ok, candidate} = Acts.verify(candidate)
      Proposals.set(candidate.proposal["id"], :passed, :approved)

      # Sequence numbers start again in epoch 1, so its rows are numbered below
      # the first row of the range.
      for {epoch, seq, q} <- [{0, 5, 1}, {0, 6, 2}, {1, 1, 3}, {1, 2, 4}] do
        result = %{"status" => "answered", "value" => "routine", "residual" => nil}
        seam_row(slot, candidate, seq, %{"q" => q}, result, epoch)
      end

      {:ok, slot} = Acts.build_shadow(slot, candidate)
      run = shadow_run_for(candidate.id)
      assert run.journal["n"] == 4

      {:ok, _run} = ShadowRunner.replay(run)
      run = shadow_run_for(candidate.id)
      assert run.complete
      assert run.counts["n"] == 4
      assert run.gate == :pass

      ranged =
        SeamRow
        |> Ash.Query.for_read(:range, %{
          slot_id: slot.id,
          from_epoch: 0,
          from_seq: 6,
          to_epoch: 1,
          to_seq: 1
        })
        |> Ash.Query.sort(epoch: :asc, seq: :asc)
        |> Ash.read!(authorize?: false)

      assert Enum.map(ranged, &{&1.epoch, &1.seq}) == [{0, 6}, {1, 1}]

      assert {:ok, %{epoch: 1}} = Acts.promote(slot, candidate)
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

  # Proposes a rival with these answers, replays it over `journal` and reads the run back.
  defp replay_rival(slot, answers, journal, opts \\ []) do
    rival = Acts.propose!(slot, [locator: %{"answers" => answers}] ++ opts)
    {:ok, rival} = Acts.verify(rival)
    run = Acts.start_shadow_run!(slot, rival, journal)
    {:ok, _run} = ShadowRunner.replay(run)
    Ash.get!(ShadowRun, run.id, authorize?: false)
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

  defp seam_row(slot, candidate, seq, request, result, epoch \\ 0) do
    Ash.create!(
      SeamRow,
      %{
        slot_id: slot.id,
        epoch: epoch,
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
