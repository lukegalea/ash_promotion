defmodule AshPromotion.Changes.RecordPromotion do
  @moduledoc "Stamps who promoted and when, on the candidate's `:promote`/`:rollback` transition."

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _ctx) do
    promoted_by_id = Ash.Changeset.get_argument(changeset, :promoted_by_id)
    now = DateTime.utc_now()

    changeset
    |> Ash.Changeset.force_change_attribute(:promoted_by_id, promoted_by_id)
    |> Ash.Changeset.force_change_attribute(:promoted_at, now)
  end
end
