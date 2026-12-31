defmodule AshPromotion.ReopenTest do
  @moduledoc """
  Drift reopens a proposal, never promotes: the reading sweep writes
  `check: :incomplete, code: "reopened:drift"` on the current candidate's
  linked proposal through the scripted `AshPromotion.Proposal` behaviour when
  the shadow drift exceeds the slot's declared `drift_max` — never at or
  below it, never without a `drift_max`, and never twice.
  """

  use Promotion.Test.DataCase, async: false

  require Ash.Query

  alias AshPromotion.Reopen
  alias AshPromotion.Sweeps.Reading

  test "drift over the threshold reopens the current candidate's proposal" do
    slot = Acts.open_slot!(slot_key(), %{}, drift_max: 0.5)
    {slot, current} = promote_current(slot)

    diverged_row(slot, current, 1)
    diverged_row(slot, current, 2)

    assert {:ok, %{reopen: :ok}} = Reading.run(slot)

    assert [{ref, :incomplete, "reopened:drift", evidence}] = reopens()
    assert ref == current.proposal["id"]
    assert evidence == %{"slot" => slot.key, "epoch" => 1, "drift" => 1.0}
    assert slot_row(slot.id).current_candidate_id == current.id
  end

  test "drift at the threshold does not reopen — only exceeding it does" do
    slot = Acts.open_slot!(slot_key(), %{}, drift_max: 1.0)
    {slot, current} = promote_current(slot)

    diverged_row(slot, current, 1)
    diverged_row(slot, current, 2)

    assert {:ok, %{reopen: :none}} = Reading.run(slot)
    assert reopens() == []
  end

  test "no drift_max means no reopen, however high the drift" do
    slot = Acts.open_slot!(slot_key())
    {slot, current} = promote_current(slot)

    diverged_row(slot, current, 1)
    diverged_row(slot, current, 2)

    assert {:ok, %{reopen: :none}} = Reading.run(slot)
    assert reopens() == []
  end

  test "reopening is idempotent — an already-reopened proposal is left alone" do
    slot = Acts.open_slot!(slot_key(), %{}, drift_max: 0.5)
    {slot, current} = promote_current(slot)

    diverged_row(slot, current, 1)
    diverged_row(slot, current, 2)

    Proposals.set(current.proposal["id"], :incomplete, :proposed, "reopened:drift")

    assert {:ok, %{reopen: :ok}} = Reading.run(slot)
    assert reopens() == []
  end

  test "a slot with no current candidate refuses to reopen" do
    slot = Acts.open_slot!(slot_key(), %{}, drift_max: 0.5)

    assert {:error, :no_current_candidate} = Reopen.record_drift(slot)
    assert reopens() == []
  end

  test "record_drift records the evidence it is given" do
    slot = Acts.open_slot!(slot_key(), %{}, drift_max: 0.5)
    {slot, current} = promote_current(slot)

    reading = %{"asks" => 4, "drift" => 0.75}

    {:ok, slot} =
      Ash.update(slot, %{reading: reading}, action: :record_reading, authorize?: false)

    assert :ok = Reopen.record_drift(slot)

    ref = current.proposal["id"]
    key = slot.key

    assert [
             {^ref, :incomplete, "reopened:drift",
              %{"slot" => ^key, "epoch" => 1, "drift" => 0.75}}
           ] = reopens()
  end

  # The log also carries the verify-time check records; only the reopens
  # interest these tests.
  defp reopens do
    Enum.filter(Proposals.log(), fn {_ref, check, code, _evidence} ->
      check == :incomplete and code == "reopened:drift"
    end)
  end

  defp slot_key, do: "reopen.w7.#{System.unique_integer([:positive])}"

  defp diverged_row(slot, candidate, seq) do
    Ash.create!(
      SeamRow,
      %{
        slot_id: slot.id,
        epoch: slot.epoch,
        seq: seq,
        request_id: Ash.UUID.generate(),
        request: %{"q" => seq},
        result: %{"status" => "answered", "value" => "routine", "residual" => nil},
        candidate_id: candidate.id,
        shadow: %{"candidate_id" => "shadow", "result" => %{"diff" => true}},
        latency_us: 100
      },
      action: :record,
      authorize?: false
    )
  end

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

    Acts.complete_shadow_run!(run, counts(), :pass,
      digest: AshPromotion.ShadowRunner.journal_digest([])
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

  defp slot_row(slot_id) do
    Slot |> Ash.Query.filter(id: slot_id) |> Ash.read_one!(authorize?: false)
  end
end
