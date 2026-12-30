defmodule AshPromotion.ReadingTest do
  @moduledoc """
  The observe reading as a pure function of the slot's seam rows: shares,
  latency percentiles and the shadow drift.
  """

  use Promotion.Test.DataCase, async: false

  require Ash.Query

  test "an empty window reads as an empty reading" do
    assert AshPromotion.Reading.compute([], nil) == %{
             asks: 0,
             unknown_share: 0.0,
             residual_share: 0.0,
             p50_us: nil,
             p99_us: nil,
             left_shift: 0.0,
             drift: nil
           }
  end

  test "the reading is computed from the window's seam rows" do
    slot = Acts.open_slot!("reading.slot")
    candidate = Acts.propose!(slot)
    rival = Acts.propose!(slot)

    seam_row(
      slot,
      candidate,
      1,
      %{"status" => "answered", "value" => "routine", "residual" => nil},
      100,
      nil
    )

    seam_row(
      slot,
      candidate,
      2,
      %{"status" => "answered", "value" => "escalate", "residual" => "route-ref"},
      300,
      nil
    )

    seam_row(
      slot,
      candidate,
      3,
      %{"status" => "unknown", "value" => nil, "residual" => nil},
      200,
      nil
    )

    seam_row(
      slot,
      candidate,
      4,
      %{"status" => "answered", "value" => "routine", "residual" => nil},
      400,
      %{
        "candidate_id" => rival.id,
        "result" => %{"status" => "answered", "value" => "review", "diff" => true}
      }
    )

    {:ok, rows} =
      SeamRow
      |> Ash.Query.filter(slot_id == ^slot.id)
      |> Ash.read(authorize?: false)

    reading = AshPromotion.Reading.compute(rows, nil)

    assert reading.asks == 4
    assert reading.left_shift == 0.25
    assert reading.residual_share == 0.25
    assert reading.unknown_share == 0.25
    assert reading.p50_us == 200
    assert reading.p99_us == 300
    assert reading.drift == 1.0
  end

  defp seam_row(slot, candidate, seq, result, latency_us, shadow) do
    Ash.create!(
      SeamRow,
      %{
        slot_id: slot.id,
        epoch: 0,
        seq: seq,
        request_id: Ash.UUID.generate(),
        request: %{"q" => seq},
        result: result,
        candidate_id: candidate.id,
        shadow: shadow,
        latency_us: latency_us
      },
      action: :record,
      authorize?: false
    )
  end
end
