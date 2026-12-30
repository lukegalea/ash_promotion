defmodule AshPromotion.ShadowPurityTest do
  @moduledoc """
  Invariant I8: a shadow evaluation never serves a caller and never applies an
  effect — its answer rides the seam row's `shadow` lane only.
  """

  use Promotion.Test.DataCase, async: false

  require Ash.Query

  alias AshPromotion.ShadowRunner

  test "the caller's answer is the current candidate's; the shadow's answer rides the row" do
    {slot, candidate} = promoted_slot("purity.main", %{Jcs.encode(%{"q" => 1}) => "routine"})

    rival =
      Acts.propose!(slot, locator: %{"answers" => %{Jcs.encode(%{"q" => 1}) => "review"}})

    {:ok, rival} = Acts.verify(rival)
    Proposals.set(rival.proposal["id"], :passed, :proposed)
    {:ok, _shadowed} = Acts.build_shadow(slot, rival)

    slot = Ash.get!(Slot, slot.id, authorize?: false)
    AshPromotion.Pointer.refresh(slot)

    assert {:ok, result} = AshPromotion.ask("purity.main", %{"q" => 1})
    assert result.status == :answered
    assert result.value == "routine"
    assert result.candidate_id == candidate.id

    {:ok, [row]} =
      SeamRow
      |> Ash.Query.filter(slot_id == ^slot.id)
      |> Ash.read(authorize?: false)

    assert row.result["value"] == "routine"
    assert row.shadow["candidate_id"] == rival.id
    assert row.shadow["result"]["value"] == "review"
    assert row.shadow["result"]["diff"] == true
  end

  test "a parked shadow evaluation never displaces the caller's answer" do
    {slot, _candidate} = promoted_slot("purity.park", %{Jcs.encode(%{"q" => 1}) => "routine"})

    rival =
      Acts.propose!(
        slot,
        locator: %{"answers" => %{Jcs.encode(%{"q" => 1}) => "review"}},
        decoder_opts: %{"park_ms" => 300}
      )

    {:ok, rival} = Acts.verify(rival)
    Proposals.set(rival.proposal["id"], :passed, :proposed)
    {:ok, _shadowed} = Acts.build_shadow(slot, rival)

    slot = Ash.get!(Slot, slot.id, authorize?: false)
    AshPromotion.Pointer.refresh(slot)

    assert {:ok, result} = AshPromotion.ask("purity.park", %{"q" => 1})
    assert result.value == "routine"

    Process.sleep(350)

    {:ok, [row]} =
      SeamRow
      |> Ash.Query.filter(slot_id == ^slot.id)
      |> Ash.read(authorize?: false)

    assert row.result["value"] == "routine"
    assert row.shadow["candidate_id"] == rival.id
    assert row.shadow["result"]["value"] == "review"
    assert row.shadow["result"]["diff"] == true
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

  defp empty_window do
    %{"from_epoch" => 0, "from_seq" => 1, "to_epoch" => 0, "to_seq" => 0, "n" => 0}
  end

  defp test_route do
    %{"kind" => :human_verdict, "target" => "test.verdict"}
  end

  defp shadow_run_for(candidate_id) do
    ShadowRun |> Ash.Query.filter(candidate_id: candidate_id) |> Ash.read_one!(authorize?: false)
  end
end
