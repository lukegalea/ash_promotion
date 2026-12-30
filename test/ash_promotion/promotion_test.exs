defmodule AshPromotion.PromotionTest do
  use Promotion.Test.DataCase, async: false

  require Ash.Query

  describe "I1: build_shadow gates on a passed check and one shadow per slot" do
    test "refuses a candidate whose proposal check is not passed" do
      slot = Acts.open_slot!(slot_key())
      candidate = verified_candidate(slot, check: :unchecked)

      assert {:error, {:check_not_passed, :unchecked}} = Acts.build_shadow(slot, candidate)
    end

    test "shadows a passed candidate and points the slot at it" do
      slot = Acts.open_slot!(slot_key())
      candidate = verified_candidate(slot)

      assert {:ok, shadowed} = Acts.build_shadow(slot, candidate)
      assert shadowed.shadow_candidate_id == candidate.id
      assert candidate_row(candidate.id).status == :shadow
      assert shadow_run_for(candidate.id).journal["n"] == 0
    end

    test "refuses a second shadow while one is present" do
      slot = Acts.open_slot!(slot_key())
      first = verified_candidate(slot)
      {:ok, shadowed} = Acts.build_shadow(slot, first)

      second = verified_candidate(slot)

      assert {:error, {:unexpected_status, :slot, :shadow_present}} =
               Acts.build_shadow(shadowed, second)
    end
  end

  describe "I2: promote requires a completed passing run and an approval" do
    test "refuses with no completed shadow run" do
      slot = Acts.open_slot!(slot_key())
      {slot, _current} = promote_current(slot)
      candidate = verified_candidate(slot)
      {:ok, shadowed} = Acts.build_shadow(slot, candidate)

      assert {:error, {:no_shadow_run, _}} = Acts.promote(shadowed, candidate)
    end

    test "refuses a failing gate" do
      slot = Acts.open_slot!(slot_key())
      {slot, _current} = promote_current(slot)
      candidate = verified_candidate(slot)
      {:ok, shadowed} = Acts.build_shadow(slot, candidate)
      pass_shadow_run(candidate, gate: :fail)

      assert {:error, {:gate, :fail}} = Acts.promote(shadowed, candidate)
    end

    test "refuses an inconclusive gate" do
      slot = Acts.open_slot!(slot_key())
      {slot, _current} = promote_current(slot)
      candidate = verified_candidate(slot)
      {:ok, shadowed} = Acts.build_shadow(slot, candidate)
      pass_shadow_run(candidate, gate: :inconclusive)

      assert {:error, {:gate, :inconclusive}} = Acts.promote(shadowed, candidate)
    end

    test "refuses an unapproved proposal, then promotes once approved" do
      slot = Acts.open_slot!(slot_key())
      {slot, retired} = promote_current(slot)
      candidate = verified_candidate(slot, disposition: :proposed)
      {:ok, shadowed} = Acts.build_shadow(slot, candidate)
      pass_shadow_run(candidate)

      assert {:error, {:not_approved, :proposed}} = Acts.promote(shadowed, candidate)

      Proposals.set(candidate.proposal["id"], :passed, :approved)

      assert {:ok, promoted} = Acts.promote(shadowed, candidate)
      assert promoted.epoch == 2
      assert promoted.current_candidate_id == candidate.id
      assert promoted.retired_candidate_id == retired.id
      assert candidate_row(candidate.id).status == :active
      assert candidate_row(retired.id).status == :retired
    end
  end

  describe "I4: the swap is one conditional update per epoch" do
    test "a promote attempt on a stale slot struct loses and the epoch stands" do
      slot = Acts.open_slot!(slot_key())
      {after_first, first} = promote_current(slot)
      assert after_first.epoch == 1
      assert after_first.current_candidate_id == first.id

      {promoted, second} = promote_current(after_first)
      assert promoted.epoch == 2
      assert promoted.current_candidate_id == second.id
      assert promoted.retired_candidate_id == first.id

      stale = slot_row(promoted.id)
      third = verified_candidate(stale, disposition: :proposed)

      assert {:error, _refused} =
               Ash.update(stale, %{candidate_id: third.id}, action: :promote, authorize?: false)

      fresh = slot_row(promoted.id)
      assert fresh.epoch == 2
      assert fresh.current_candidate_id == second.id
      assert fresh.retired_candidate_id == first.id
    end
  end

  describe "I5: rollback is the symmetric swap while the retired is warm" do
    test "swaps back and forth, and refuses once the retired is released" do
      slot = Acts.open_slot!(slot_key())
      {after_first, first} = promote_current(slot)
      {after_second, second} = promote_current(after_first)

      assert after_second.epoch == 2
      assert after_second.current_candidate_id == second.id
      assert after_second.retired_candidate_id == first.id

      assert {:ok, purged} = Acts.purge(after_second)
      assert purged.retired_candidate_id == nil
      assert candidate_row(first.id).status == :released

      {after_third, third} = promote_current(purged)
      assert after_third.epoch == 3
      assert after_third.retired_candidate_id == second.id

      assert {:ok, back_once} = Acts.rollback(after_third)
      assert back_once.epoch == 4
      assert back_once.current_candidate_id == second.id
      assert back_once.retired_candidate_id == third.id
      assert candidate_row(second.id).status == :active
      assert candidate_row(third.id).status == :retired

      assert {:ok, back_twice} = Acts.rollback(back_once)
      assert back_twice.epoch == 5
      assert back_twice.current_candidate_id == third.id
      assert back_twice.retired_candidate_id == second.id

      assert {:ok, back_thrice} = Acts.rollback(back_twice)
      assert back_thrice.epoch == 6
      assert back_thrice.current_candidate_id == second.id
      assert back_thrice.retired_candidate_id == third.id
      assert candidate_row(second.id).status == :active
      assert candidate_row(third.id).status == :retired

      assert {:ok, released} = Acts.purge(back_thrice)
      assert released.retired_candidate_id == nil

      assert {:error, {:unexpected_status, :slot, :no_retired}} = Acts.rollback(released)
    end

    test "refuses rollback when no retired candidate was ever set" do
      slot = Acts.open_slot!(slot_key())

      assert {:error, {:unexpected_status, :slot, :no_retired}} = Acts.rollback(slot)
    end
  end

  defp slot_key, do: "promotion.i1-i5.#{System.unique_integer([:positive])}"

  defp verified_candidate(slot, opts \\ []) do
    candidate = Acts.propose!(slot, opts)

    Proposals.set(
      candidate.proposal["id"],
      Keyword.get(opts, :check, :passed),
      Keyword.get(opts, :disposition, :approved)
    )

    {:ok, verified} = Acts.verify(candidate)
    verified
  end

  defp promote_current(slot, opts \\ []) do
    candidate = verified_candidate(slot, opts)
    {:ok, shadowed} = Acts.build_shadow(slot, candidate)
    pass_shadow_run(candidate)
    {:ok, promoted} = Acts.promote(shadowed, candidate, Keyword.take(opts, [:guard]))
    {promoted, candidate}
  end

  # The run SetShadow opened for this candidate; the test completes it with a
  # digest recomputed over the journal range the run declares.
  defp pass_shadow_run(candidate, opts \\ []) do
    run = shadow_run_for(candidate.id)

    Acts.complete_shadow_run!(run, counts(), Keyword.get(opts, :gate, :pass),
      digest: journal_digest()
    )
  end

  defp shadow_run_for(candidate_id) do
    ShadowRun |> Ash.Query.filter(candidate_id: candidate_id) |> Ash.read_one!(authorize?: false)
  end

  defp counts do
    %{
      n: 0,
      reproduced: 0,
      agree: 0,
      diverge: 0,
      unknown_current: 0,
      unknown_candidate: 0,
      unreproducible: 0,
      errored: 0
    }
  end

  defp journal_digest(rows \\ []), do: AshPromotion.ShadowRunner.journal_digest(rows)

  defp slot_row(slot_id) do
    Slot |> Ash.Query.filter(id: slot_id) |> Ash.read_one!(authorize?: false)
  end

  defp candidate_row(candidate_id) do
    Candidate |> Ash.Query.filter(id: candidate_id) |> Ash.read_one!(authorize?: false)
  end
end
