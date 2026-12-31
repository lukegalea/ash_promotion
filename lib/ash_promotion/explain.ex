defmodule AshPromotion.Explain do
  @moduledoc """
  "Why did this value count?" — an `ash_provenance`-shaped plain map for one
  seam row: a step list naming slot_key → epoch → candidate_id → artifact
  digest → status/value → residual ref, and the gaps.

  A result always names its epoch and the artifact digest that served it, so
  lineage reconstructs why a value counted without re-calling the instrument.

  Gap `:not_recorded` — the provenance vocabulary's reason for an answer
  whose explaining artifact is gone: when the candidate was RELEASED before
  the row was recorded (`released_at` precedes the row's `recorded_at`), the
  artifact step carries a note and the gaps list carries
  `%{kind: :not_recorded, of: ..., summary: ...}`. A candidate still warm, or
  released only after the row, leaves no gap.

  Pure: `from_row/2` reads only the row map and the `ctx` map —
  `%{slot: ..., candidate: ...}` as records or plain maps. It fetches
  nothing; a missing slot or candidate shows as a `nil` step value.
  """

  @type row :: map()

  @spec from_row(row(), ctx :: map()) :: %{steps: [map()], gaps: [map()]}
  def from_row(row, ctx \\ %{}) do
    slot = ctx[:slot]
    candidate = ctx[:candidate]
    result = Map.get(row, :result) || %{}
    artifact = (candidate && Map.get(candidate, :artifact)) || %{}

    released? = released_before_recorded?(candidate, row)
    note = if released?, do: note(candidate, row), else: nil

    steps = [
      %{step: :slot, value: slot && Map.get(slot, :key), note: nil},
      %{step: :epoch, value: Map.get(row, :epoch), note: nil},
      %{step: :candidate, value: Map.get(row, :candidate_id), note: nil},
      %{step: :artifact, value: artifact["content_hash"], note: note},
      %{
        step: :result,
        value: %{"status" => result["status"], "value" => result["value"]},
        note: nil
      },
      %{step: :residual, value: result["residual"], note: nil}
    ]

    gaps =
      if released? do
        [
          %{
            kind: :not_recorded,
            of: "candidate:#{Map.get(row, :candidate_id)}",
            summary: note
          }
        ]
      else
        []
      end

    %{steps: steps, gaps: gaps}
  end

  # The specced gap: the candidate's `released_at` precedes the row's
  # `recorded_at` — the artifact was released before its rows were explained.
  defp released_before_recorded?(candidate, row) do
    released = candidate && Map.get(candidate, :released_at)
    recorded = Map.get(row, :recorded_at)

    released != nil and recorded != nil and DateTime.compare(released, recorded) == :lt
  end

  defp note(candidate, row) do
    released = Map.get(candidate, :released_at)
    recorded = Map.get(row, :recorded_at)

    "released #{released} before the row was recorded #{recorded}; the explaining artifact is gone"
  end
end
