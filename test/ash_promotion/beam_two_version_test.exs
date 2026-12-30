defmodule AshPromotion.BeamTwoVersionTest do
  use Promotion.Test.DataCase, async: false

  require Ash.Query

  test "a second promote is refused while the retired candidate is unreleased, then lands once purged (I7)" do
    slot = Acts.open_slot!(slot_key())
    beam = [kind: :beam, type: "module"]

    {after_first, first} = promote_current(slot, beam)
    assert after_first.epoch == 1

    {promoted, second} = promote_current(after_first, beam)
    assert promoted.epoch == 2
    assert promoted.current_candidate_id == second.id
    assert promoted.retired_candidate_id == first.id

    third = verified_candidate(after_first, beam)
    {:ok, shadowed} = Acts.build_shadow(promoted, third)
    pass_shadow_run(third)
    Proposals.set(third.proposal["id"], :passed, :approved)

    assert {:error, {:old_unreleased, refused}} = Acts.promote(shadowed, third)
    assert refused == first.id

    fresh = slot_row(promoted.id)
    assert fresh.epoch == 2
    assert fresh.current_candidate_id == second.id
    assert fresh.retired_candidate_id == first.id

    assert {:ok, purged} = Acts.purge(fresh)
    assert purged.retired_candidate_id == nil
    assert candidate_row(first.id).status == :released

    assert {:ok, landed} = Acts.promote(purged, third)
    assert landed.epoch == 3
    assert landed.current_candidate_id == third.id
    assert candidate_row(third.id).status == :active
    assert candidate_row(second.id).status == :retired
  end

  defp slot_key, do: "beam.i7.#{System.unique_integer([:positive])}"

  defp verified_candidate(slot, opts) do
    candidate = Acts.propose!(slot, opts)
    Proposals.set(candidate.proposal["id"], :passed, :approved)
    {:ok, verified} = Acts.verify(candidate)
    verified
  end

  defp promote_current(slot, opts) do
    candidate = verified_candidate(slot, opts)
    {:ok, shadowed} = Acts.build_shadow(slot, candidate)
    pass_shadow_run(candidate)
    {:ok, promoted} = Acts.promote(shadowed, candidate)
    {promoted, candidate}
  end

  # The run SetShadow opened for this candidate, completed with a digest
  # recomputed over the empty journal range it declares.
  defp pass_shadow_run(candidate) do
    run = shadow_run_for(candidate.id)
    Acts.complete_shadow_run!(run, counts(), :pass, digest: journal_digest())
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
