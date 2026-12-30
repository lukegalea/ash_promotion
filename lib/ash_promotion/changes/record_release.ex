defmodule AshPromotion.Changes.RecordRelease do
  @moduledoc "Stamps when the candidate was released, on the `:purge` transition."

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _ctx) do
    Ash.Changeset.force_change_attribute(changeset, :released_at, DateTime.utc_now())
  end
end
