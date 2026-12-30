defmodule AshPromotion.Validations.ShadowPresent do
  @moduledoc "I2: `:promote` promotes the slot's shadow candidate — no other."

  use Ash.Resource.Validation

  alias AshPromotion.Validations.Common
  alias AshPromotion.Validations.ShadowFree, as: Refuse

  @impl true
  def validate(changeset, _opts, _ctx) do
    slot = changeset.data
    candidate_id = Ash.Changeset.get_argument(changeset, :candidate_id)

    if slot.shadow_candidate_id == candidate_id and not is_nil(candidate_id) do
      with {:ok, candidate} <- Common.candidate!(slot, candidate_id) do
        if candidate.status == :shadow do
          :ok
        else
          Refuse.refuse({:unexpected_status, :candidate, candidate.status})
        end
      else
        {:error, reason} -> Refuse.refuse(reason)
      end
    else
      Refuse.refuse({:unexpected_status, :slot, :no_shadow})
    end
  end
end
