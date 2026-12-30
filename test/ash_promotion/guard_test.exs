defmodule AshPromotion.GuardTest do
  use Promotion.Test.DataCase, async: false

  require Ash.Query

  @guard %{"max_unknown_share" => 0.3, "window" => 2}

  test "stores the guard a person set at promote" do
    slot = Acts.open_slot!(slot_key())
    {promoted, _candidate} = promote_current(slot, guard: @guard)

    assert promoted.guard == @guard
    assert slot_row(promoted.id).guard == @guard
  end

  test "demotes by guard while the retired is warm, and refuses once it is released" do
    slot = Acts.open_slot!(slot_key())
    {slot, first} = promote_current(slot, guard: @guard)
    {promoted, second} = promote_current(slot)

    assert promoted.epoch == 2
    assert promoted.current_candidate_id == second.id
    assert promoted.retired_candidate_id == first.id

    assert {:ok, demoted} = Acts.demote_by_guard(promoted)
    assert demoted.epoch == 3
    assert demoted.current_candidate_id == first.id
    assert demoted.retired_candidate_id == second.id

    persisted = slot_row(demoted.id)
    assert persisted.reading == %{"demoted_by" => "guard"}
    assert candidate_row(first.id).status == :active
    assert candidate_row(second.id).status == :retired

    assert {:ok, purged} = Acts.purge(demoted)
    assert purged.retired_candidate_id == nil

    assert {:error, {:unexpected_status, :slot, :no_retired}} = Acts.demote_by_guard(purged)
  end

  defp slot_key, do: "guard.i10.#{System.unique_integer([:positive])}"

  defp verified_candidate(slot, opts \\ []) do
    candidate = Acts.propose!(slot, opts)
    Proposals.set(candidate.proposal["id"], :passed, :approved)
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
