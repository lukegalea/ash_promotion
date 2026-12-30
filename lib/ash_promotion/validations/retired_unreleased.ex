defmodule AshPromotion.Validations.RetiredUnreleased do
  @moduledoc """
  I7 (and the slot's three-candidate structure): a second promote is refused
  while a retired candidate is unreleased. For the BEAM kind this is the OTP
  two-version rule — the runtime holds two versions of a module, and a third
  load kills one callers may still hold.
  """

  use Ash.Resource.Validation

  alias AshPromotion.Validations.ShadowFree, as: Refuse

  @impl true
  def validate(changeset, _opts, _ctx) do
    case changeset.data.retired_candidate_id do
      nil -> :ok
      id -> Refuse.refuse({:old_unreleased, id})
    end
  end
end
