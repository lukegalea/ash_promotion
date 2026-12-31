defmodule AshPromotion.SweepsTest do
  @moduledoc """
  The loop that reopens: the reading sweep's window and guard (demote while
  the retired is warm, only the flag once it is released), the purge sweep's
  refusal as telemetry — never an error — and the trim sweep's journal cap.
  The sweep actions are what the scheduled triggers run.
  """

  use Promotion.Test.DataCase, async: false

  require Ash.Query

  alias AshPromotion.Sweeps.{Purge, Reading, Trim}

  @guard %{"max_unknown_share" => 0.5, "window" => 2}

  # ---------------------------------------------------------------- reading

  test "records the reading over the current epoch's last-N window" do
    slot =
      Acts.open_slot!(slot_key(), %{},
        journal: %{"record" => true, "sample" => 1.0, "max_rows" => 4}
      )

    candidate = Acts.propose!(slot)

    seam_row(slot, candidate, 1, unknown(), 50)
    seam_row(slot, candidate, 2, answered("routine"), 100)
    seam_row(slot, candidate, 3, answered("routine"), 200)
    seam_row(slot, candidate, 4, answered("review", residual: "route-ref"), 300)
    seam_row(slot, candidate, 5, answered("routine"), 400)

    assert {:ok, %{reading: reading, guard: :none, reopen: :none}} =
             Reading.run(slot)

    # The window is the last 4 rows of the CURRENT epoch by seq desc — rows
    # 5, 4, 3, 2; row 1's unknown never enters the reading.
    assert reading == %{
             "asks" => 4,
             "unknown_share" => 0.0,
             "residual_share" => 0.25,
             "p50_us" => 200,
             "p99_us" => 300,
             "left_shift" => 0.75,
             "drift" => nil
           }

    stored = slot_row(slot.id)
    assert stored.reading["asks"] == 4
  end

  test "a guard breach demotes while the retired candidate is warm" do
    slot = Acts.open_slot!(slot_key())
    {slot, first} = promote_current(slot, guard: @guard)
    {slot, second} = promote_current(slot, guard: @guard)

    assert slot.epoch == 2

    seam_row(slot, second, 1, unknown(), 100)
    seam_row(slot, second, 2, unknown(), 100)

    assert {:ok, %{guard: :demoted, reopen: :none}} = Reading.run(slot)

    demoted = slot_row(slot.id)
    assert demoted.epoch == 3
    assert demoted.current_candidate_id == first.id
    assert demoted.retired_candidate_id == second.id
    assert demoted.reading["demoted_by"] == "guard"
    assert demoted.reading["asks"] == 2
    assert demoted.reading["unknown_share"] == 1.0
    assert candidate_row(first.id).status == :active
    assert candidate_row(second.id).status == :retired
  end

  test "after the purge the same breach only flags the reading" do
    slot = Acts.open_slot!(slot_key())
    {slot, first} = promote_current(slot, guard: @guard)
    {slot, second} = promote_current(slot, guard: @guard)

    assert {:ok, slot} = Acts.purge(slot)

    seam_row(slot, first, 1, unknown(), 100)
    seam_row(slot, first, 2, unknown(), 100)

    assert {:ok, %{guard: :flagged}} = Reading.run(slot)

    flagged = slot_row(slot.id)
    assert flagged.reading["guard_breached"] == true
    assert flagged.epoch == 2
    assert flagged.current_candidate_id == second.id
  end

  test "a guard window within the threshold demotes nothing" do
    slot = Acts.open_slot!(slot_key())
    {slot, _first} = promote_current(slot, guard: @guard)
    {slot, second} = promote_current(slot, guard: @guard)

    seam_row(slot, second, 1, answered("routine"), 100)
    seam_row(slot, second, 2, unknown(), 100)

    assert {:ok, %{guard: :within}} = Reading.run(slot)
    assert slot_row(slot.id).epoch == 2
  end

  # ------------------------------------------------------------------ purge

  test "the purge sweep's refusal is telemetry, not an error" do
    slot = Acts.open_slot!(slot_key())
    {slot, first} = promote_current(slot)
    {slot, _second} = promote_current(slot)

    handler_id = "purge-refused-test-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:ash_promotion, :slot, :purge, :refused],
        &__MODULE__.handle_event/4,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    # An evaluation parked inside evaluate/3: the sweep must not raise.
    AshPromotion.Counters.enter(first.id)

    key = slot.key

    assert {:ok, {:refused, {:in_flight, 1}}} = Purge.run(slot)

    assert_received {:telemetry, [:ash_promotion, :slot, :purge, :refused], %{},
                     %{slot_key: ^key, references: 1}}

    fresh = slot_row(slot.id)
    assert fresh.retired_candidate_id == first.id
    assert candidate_row(first.id).status == :retired

    AshPromotion.Counters.leave(first.id)

    assert {:ok, {:purged, purged}} = Purge.run(slot)
    assert purged.retired_candidate_id == nil
    assert candidate_row(first.id).status == :released

    assert {:ok, :nothing_retired} = Purge.run(purged)
  end

  # ------------------------------------------------------------------- trim

  test "the trim sweep deletes the oldest rows down to the cap" do
    slot =
      Acts.open_slot!(slot_key(), %{},
        journal: %{"record" => true, "sample" => 1.0, "max_rows" => 3}
      )

    candidate = Acts.propose!(slot)

    for seq <- 1..5 do
      seam_row(slot, candidate, seq, answered("routine"), 100)
    end

    assert {:ok, {:trimmed, 2}} = Trim.run(slot)
    assert remaining_seqs(slot) == [3, 4, 5]

    assert {:ok, :within_cap} = Trim.run(slot)
    assert remaining_seqs(slot) == [3, 4, 5]
  end

  # ------------------------------------------------- the scheduled triggers

  test "the sweep actions the triggers call run the sweeps" do
    slot =
      Acts.open_slot!(slot_key(), %{},
        journal: %{"record" => true, "sample" => 1.0, "max_rows" => 2}
      )

    candidate = Acts.propose!(slot)

    for seq <- 1..4 do
      seam_row(slot, candidate, seq, answered("routine"), 100)
    end

    Ash.update!(slot, %{}, action: :sweep_reading, authorize?: false)
    assert slot_row(slot.id).reading["asks"] == 2

    Ash.update!(slot, %{}, action: :sweep_trim, authorize?: false)
    assert remaining_seqs(slot) == [3, 4]

    {slot, _retired} = promote_current(slot_row(slot.id))
    assert {:ok, _} = Ash.update(slot_row(slot.id), %{}, action: :sweep_purge, authorize?: false)
    assert slot_row(slot.id).retired_candidate_id == nil
  end

  test "run_all sweeps every slot of the host" do
    slot =
      Acts.open_slot!(slot_key(), %{},
        journal: %{"record" => true, "sample" => 1.0, "max_rows" => 1}
      )

    candidate = Acts.propose!(slot)
    seam_row(slot, candidate, 1, answered("routine"), 100)
    seam_row(slot, candidate, 2, answered("routine"), 100)

    results = Trim.run_all()

    key = slot.key

    assert [{^key, {:ok, {:trimmed, 1}}}] =
             Enum.filter(results, fn {swept_key, _} -> swept_key == slot.key end)

    assert remaining_seqs(slot) == [2]
  end

  # -------------------------------------------------------------- support

  def handle_event(event, measurements, metadata, nil) do
    send(self(), {:telemetry, event, measurements, metadata})
  end

  defp slot_key, do: "sweep.w7.#{System.unique_integer([:positive])}"

  defp answered(value, opts \\ []) do
    %{"status" => "answered", "value" => value, "residual" => opts[:residual]}
  end

  defp unknown do
    %{"status" => "unknown", "value" => nil, "residual" => nil}
  end

  defp seam_row(slot, candidate, seq, result, latency_us, opts \\ []) do
    Ash.create!(
      SeamRow,
      %{
        slot_id: slot.id,
        epoch: slot.epoch,
        seq: seq,
        request_id: Ash.UUID.generate(),
        request: %{"q" => seq},
        result: result,
        candidate_id: candidate.id,
        shadow: opts[:shadow],
        latency_us: latency_us
      },
      action: :record,
      authorize?: false
    )
  end

  defp remaining_seqs(slot) do
    SeamRow
    |> Ash.Query.filter(slot_id == ^slot.id)
    |> Ash.Query.sort(seq: :asc)
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.seq)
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

  # The run SetShadow opened for this candidate, completed with the digest
  # recomputed over the journal range it declares.
  defp pass_shadow_run(candidate) do
    run = shadow_run_for(candidate.id)
    rows = journal_rows(candidate.slot_id, run.journal || %{})

    counts = %{
      n: length(rows),
      reproduced: length(rows),
      agree: length(rows),
      diverge: 0,
      unknown_current: 0,
      unknown_candidate: 0,
      unreproducible: 0,
      errored: 0
    }

    Acts.complete_shadow_run!(run, counts, :pass,
      digest: AshPromotion.ShadowRunner.journal_digest(rows)
    )
  end

  defp journal_rows(slot_id, journal) do
    from_epoch = journal["from_epoch"]
    from_seq = journal["from_seq"]
    to_epoch = journal["to_epoch"]
    to_seq = journal["to_seq"]

    SeamRow
    |> Ash.Query.filter(
      slot_id == ^slot_id and epoch >= ^from_epoch and epoch <= ^to_epoch and
        seq >= ^from_seq and seq <= ^to_seq
    )
    |> Ash.read!(authorize?: false)
  end

  defp shadow_run_for(candidate_id) do
    ShadowRun |> Ash.Query.filter(candidate_id: candidate_id) |> Ash.read_one!(authorize?: false)
  end

  defp slot_row(slot_id) do
    Slot |> Ash.Query.filter(id: slot_id) |> Ash.read_one!(authorize?: false)
  end

  defp candidate_row(candidate_id) do
    Candidate |> Ash.Query.filter(id: candidate_id) |> Ash.read_one!(authorize?: false)
  end
end
