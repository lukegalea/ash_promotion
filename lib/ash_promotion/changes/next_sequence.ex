defmodule AshPromotion.Changes.NextSequence do
  @moduledoc """
  The candidate's per-slot sequence: max(sequence) + 1 within its slot, set on
  `:propose` (the `AshStudio.Changes.NextVersion` pattern). The
  `[:slot_id, :sequence]` identity is the backstop.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Ash.Expr

  @impl true
  def change(changeset, _opts, _ctx) do
    slot_id = Ash.Changeset.get_attribute(changeset, :slot_id)

    previous =
      changeset.resource
      |> Ash.Query.new()
      |> Ash.Query.filter(slot_id == ^slot_id)
      |> Ash.Query.sort(sequence: :desc)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(authorize?: false)

    Ash.Changeset.force_change_attribute(
      changeset,
      :sequence,
      (previous && previous.sequence + 1) || 1
    )
  end
end
