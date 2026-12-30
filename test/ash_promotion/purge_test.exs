defmodule AshPromotion.PurgeTest do
  use Promotion.Test.DataCase, async: false

  require Ash.Query

  test "refuses the purge while an ask is parked in evaluate, then releases at zero (I6)" do
    slot = Acts.open_slot!(slot_key())
    {slot, parked} = promote_current(slot, decoder_opts: %{"park_ms" => 5000})

    candidate = verified_candidate(slot)

    task =
      Task.async(fn ->
        AshPromotion.ask(slot.key, %{"event_type" => "repeat"}, record?: false)
      end)

    wait_until(fn -> AshPromotion.Counters.in_flight(parked.id) == 1 end)

    {:ok, shadowed} = Acts.build_shadow(slot, candidate)
    pass_shadow_run(candidate)
    {:ok, promoted} = Acts.promote(shadowed, candidate)

    assert promoted.epoch == 2
    assert promoted.current_candidate_id == candidate.id
    assert promoted.retired_candidate_id == parked.id

    assert {:error, {:in_flight, 1}} = Acts.purge(promoted)

    fresh = slot_row(promoted.id)
    assert fresh.retired_candidate_id == parked.id
    assert candidate_row(parked.id).status == :retired

    assert {:ok, result} = Task.await(task, 15_000)
    assert %AshPromotion.Result{epoch: 1, candidate_id: served_id, status: :unknown} = result
    assert served_id == parked.id

    assert {:ok, purged} = Acts.purge(promoted)
    assert purged.retired_candidate_id == nil
    assert purged.epoch == 2

    released = candidate_row(parked.id)
    assert released.status == :released
    assert released.released_at != nil

    assert {:error, {:unexpected_status, :slot, :no_retired}} = Acts.purge(purged)
  end

  defp slot_key, do: "purge.i6.#{System.unique_integer([:positive])}"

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

  defp wait_until(fun, tries \\ 600)

  defp wait_until(_fun, 0) do
    raise "the parked ask never entered evaluate/3"
  end

  defp wait_until(fun, tries) do
    if fun.() do
      :ok
    else
      Process.sleep(5)
      wait_until(fun, tries - 1)
    end
  end

  defp slot_row(slot_id) do
    Slot |> Ash.Query.filter(id: slot_id) |> Ash.read_one!(authorize?: false)
  end

  defp candidate_row(candidate_id) do
    Candidate |> Ash.Query.filter(id: candidate_id) |> Ash.read_one!(authorize?: false)
  end
end
