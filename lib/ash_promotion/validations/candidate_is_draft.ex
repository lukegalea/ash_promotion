defmodule AshPromotion.Validations.CandidateIsDraft do
  @moduledoc "I1: the shadow candidate must be `:draft` and belong to this slot."

  use Ash.Resource.Validation

  alias AshPromotion.Validations.Common
  alias AshPromotion.Validations.ShadowFree, as: Refuse

  @impl true
  def validate(changeset, _opts, _ctx) do
    slot = changeset.data
    candidate_id = Ash.Changeset.get_argument(changeset, :candidate_id)

    with {:ok, candidate} <- Common.candidate!(slot, candidate_id) do
      if candidate.status == :draft do
        :ok
      else
        Refuse.refuse({:unexpected_status, :candidate, candidate.status})
      end
    else
      {:error, reason} -> Refuse.refuse(reason)
    end
  end
end
