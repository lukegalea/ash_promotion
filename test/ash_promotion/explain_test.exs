defmodule AshPromotion.ExplainTest do
  @moduledoc """
  "Why did this value count?" — the pure step list for a seam row, and the
  `:not_recorded` gap when the candidate was released before the row was
  recorded.
  """

  use ExUnit.Case, async: true

  @row %{
    epoch: 2,
    candidate_id: "c-123",
    recorded_at: ~U[2026-12-31 12:00:00Z],
    result: %{"status" => "answered", "value" => "routine", "residual" => nil}
  }

  @slot %{key: "repeat_event.route"}
  @candidate %{artifact: %{"content_hash" => "sha256:abc"}, released_at: nil}

  test "the steps name slot, epoch, candidate, artifact, result and residual" do
    %{steps: steps, gaps: gaps} =
      AshPromotion.Explain.from_row(@row, %{slot: @slot, candidate: @candidate})

    assert [
             %{step: :slot, value: "repeat_event.route", note: nil},
             %{step: :epoch, value: 2, note: nil},
             %{step: :candidate, value: "c-123", note: nil},
             %{step: :artifact, value: "sha256:abc", note: nil},
             %{step: :result, value: %{"status" => "answered", "value" => "routine"}, note: nil},
             %{step: :residual, value: nil, note: nil}
           ] = steps

    assert gaps == []
  end

  test "a residual-carrying answer names the residual ref" do
    row = put_in(@row.result["residual"], "verdict-ref")

    %{steps: steps, gaps: gaps} =
      AshPromotion.Explain.from_row(row, %{slot: @slot, candidate: @candidate})

    assert [%{step: :residual, value: "verdict-ref"}] =
             Enum.filter(steps, &(&1.step == :residual))

    assert gaps == []
  end

  test "released before recorded is a :not_recorded gap, noted on the artifact step" do
    candidate = %{
      artifact: %{"content_hash" => "sha256:gone"},
      released_at: ~U[2026-12-30 00:00:00Z]
    }

    %{steps: steps, gaps: gaps} =
      AshPromotion.Explain.from_row(@row, %{slot: @slot, candidate: candidate})

    assert [%{step: :artifact, value: "sha256:gone", note: note}] =
             Enum.filter(steps, &(&1.step == :artifact))

    assert note =~ "released"

    assert [
             %{
               kind: :not_recorded,
               of: "candidate:c-123",
               summary: summary
             }
           ] = gaps

    assert summary == note
  end

  test "released only after the row leaves no gap" do
    candidate = %{
      artifact: %{"content_hash" => "sha256:later"},
      released_at: ~U[2026-12-31 18:00:00Z]
    }

    %{steps: steps, gaps: gaps} =
      AshPromotion.Explain.from_row(@row, %{slot: @slot, candidate: candidate})

    assert [%{step: :artifact, value: "sha256:later", note: nil}] =
             Enum.filter(steps, &(&1.step == :artifact))

    assert gaps == []
  end

  test "no candidate in the context shows an empty artifact step and no gap" do
    %{steps: steps, gaps: gaps} = AshPromotion.Explain.from_row(@row, %{slot: @slot})

    assert [%{step: :artifact, value: nil, note: nil}] =
             Enum.filter(steps, &(&1.step == :artifact))

    assert gaps == []
  end

  test "an unknown result still explains what did not count" do
    row = %{
      result: %{"status" => "unknown", "value" => nil, "residual" => nil},
      epoch: 0,
      candidate_id: "c-9"
    }

    %{steps: steps, gaps: gaps} = AshPromotion.Explain.from_row(row, %{})

    assert [%{step: :result, value: %{"status" => "unknown", "value" => nil}}] =
             Enum.filter(steps, &(&1.step == :result))

    assert [%{step: :epoch, value: 0}] = Enum.filter(steps, &(&1.step == :epoch))
    assert gaps == []
  end
end
