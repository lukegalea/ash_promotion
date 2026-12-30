defmodule AshPromotion.Changes.FailShadowRun do
  @moduledoc "The `:fail` act: `complete: false`, `gate: :inconclusive` — errored is never failed."

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _ctx) do
    reasons = Ash.Changeset.get_argument_or_attribute(changeset, :gate_reasons) || []

    changeset
    |> Ash.Changeset.change_attribute(:gate, :inconclusive)
    |> Ash.Changeset.change_attribute(:complete, false)
    |> Ash.Changeset.change_attribute(:gate_reasons, List.wrap(reasons))
  end
end
