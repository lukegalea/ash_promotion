defmodule AshPromotion.TelemetryTest do
  @moduledoc "The `[:ash_promotion, :ask, :stop]` event names the slot, outcome and duration."

  use Promotion.Test.DataCase, async: false

  alias AshPromotion.ShadowRunner

  setup do
    handler_id = "ask-stop-test-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(handler_id, [:ash_promotion, :ask, :stop], &__MODULE__.handle_event/4, nil)

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  def handle_event(event, measurements, metadata, nil) do
    send(self(), {:telemetry, event, measurements, metadata})
  end

  test "an ask emits [:ash_promotion, :ask, :stop] naming the slot and its outcome" do
    answers = %{Jcs.encode(%{"q" => 1}) => "routine"}
    {_slot, candidate} = promoted_slot("telemetry.slot", answers)

    assert {:ok, result} = AshPromotion.ask("telemetry.slot", %{"q" => 1})
    assert result.status == :answered

    assert_received {:telemetry, [:ash_promotion, :ask, :stop], measurements, metadata}

    assert map_size(measurements) == 1
    assert is_integer(measurements.duration)
    assert measurements.duration == result.latency_us

    assert metadata.slot_key == "telemetry.slot"
    assert metadata.epoch == 1
    assert metadata.candidate_id == candidate.id
    assert is_binary(metadata.request_id)
    assert metadata.request_id == result.request_id
    assert metadata.outcome == :answered
    assert metadata.residual == false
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
