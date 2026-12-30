defmodule AshPromotion.Changes.TouchSlotPointer do
  @moduledoc "Refreshes the slot's serving pointer after an act, and after a purge."

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _ctx) do
    Ash.Changeset.after_action(changeset, fn _changeset, slot ->
      AshPromotion.Pointer.refresh(slot)
      {:ok, slot}
    end)
  end
end
