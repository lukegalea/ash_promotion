defmodule AshPromotion.Changes.StampRecordedAt do
  @moduledoc "Stamps `recorded_at` on every seam row."

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _ctx) do
    Ash.Changeset.force_change_attribute(changeset, :recorded_at, DateTime.utc_now())
  end
end
