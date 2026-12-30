defmodule AshPromotion.DebugReplayTest do
  @moduledoc false
  use Promotion.Test.DataCase, async: false

  alias AshPromotion.{Info, ShadowRunner}
  alias Promotion.Test.{Acts, Proposals, ShadowRun}
  require Ash.Query

  test "debug replay visibility" do
    answers = %{Jcs.encode(%{"q" => 1}) => "routine"}
    slot = Acts.open_slot!("debug.replay")
    candidate = Acts.propose!(slot, locator: %{"answers" => answers})
    {:ok, candidate} = Acts.verify(candidate)
    Proposals.set(candidate.proposal["id"], :passed, :approved)
    {:ok, slot} = Acts.build_shadow(slot, candidate)

    run0 =
      ShadowRun
      |> Ash.Query.filter(candidate_id == ^candidate.id)
      |> Ash.read_one!(authorize?: false)

    IO.puts("RUN0 JOURNAL: #{inspect(run0.journal)}")
    replayed0 = ShadowRunner.replay(run0)
    IO.puts("REPLAY0: #{inspect(replayed0)}")

    {:ok, slot} = Acts.promote(slot, candidate)

    {:ok, _} =
      Ash.create!(Info.seam_row(), %{
        slot_id: slot.id,
        epoch: 0,
        seq: 1,
        request_id: Ash.UUID.generate(),
        request: %{"q" => 1},
        result: %{"status" => "answered", "value" => "routine", "residual" => nil},
        candidate_id: candidate.id,
        latency_us: 10
      }, action: :record, authorize?: false)

    {:ok, run} =
      Ash.create(
        ShadowRun,
        %{
          slot_id: slot.id,
          candidate_id: candidate.id,
          candidate_hash: "debug-hash",
          contract_digest: slot.contract_digest,
          journal: %{"from_epoch" => 0, "from_seq" => 1, "to_epoch" => 0, "to_seq" => 1, "n" => 1},
          mode: :replay
        },
        action: :start,
        authorize?: false
      )

    IO.puts("JOURNAL: #{inspect(run.journal)}")

    rows =
      Info.seam_row()
      |> Ash.Query.new()
      |> Ash.Query.filter(slot_id == ^slot.id and epoch >= 0 and epoch <= 0 and seq >= 1 and seq <= 1)
      |> Ash.read!(authorize?: false)

    IO.puts("ROWS: #{length(rows)}")

    {:ok, replayed} = ShadowRunner.replay(run)
    IO.puts("COUNTS: #{inspect(replayed.counts)}")
    IO.puts("GATE: #{inspect(replayed.gate)}")
    IO.puts("REASONS: #{inspect(replayed.gate_reasons)}")
  end
end
