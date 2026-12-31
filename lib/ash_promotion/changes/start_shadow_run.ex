defmodule AshPromotion.Changes.StartShadowRun do
  @moduledoc "Stamps `started_at` - the run's package-owned ordering key."

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _ctx) do
    Ash.Changeset.force_change_attribute(changeset, :started_at, DateTime.utc_now())
  end
end
