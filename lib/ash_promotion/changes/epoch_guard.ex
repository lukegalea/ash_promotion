defmodule AshPromotion.Changes.EpochGuard do
  @moduledoc """
  Invariant I4: the slot act's own UPDATE is conditional on the epoch it read.
  A concurrent promote, rollback or demote moves the epoch; this act matches no
  row and loses with `Ash.Error.Changes.StaleRecord`, which the caller maps to
  `{:unexpected_status, :slot, :epoch_changed}` — one conditional update per
  row, in one transaction.
  """

  use Ash.Resource.Change
  require Ash.Expr

  @impl true
  def change(changeset, _opts, _ctx) do
    Ash.Changeset.filter(changeset, Ash.Expr.expr(epoch == ^changeset.data.epoch))
  end
end
