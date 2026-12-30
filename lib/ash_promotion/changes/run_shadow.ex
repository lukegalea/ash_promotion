defmodule AshPromotion.Changes.RunShadow do
  @moduledoc "The `:run_shadow` Oban action: replay the journal and record counts, examples and the gate."

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _ctx) do
    Ash.Changeset.after_action(changeset, fn _changeset, shadow_run ->
      AshPromotion.ShadowRunner.replay(shadow_run)
    end)
  end
end
