defmodule AshPromotion.Validations.Approved do
  @moduledoc "I2: the linked proposal's disposition must be approved — the person's recorded act."

  use Ash.Resource.Validation

  alias AshPromotion.Validations.Common
  alias AshPromotion.Validations.ShadowFree, as: Refuse

  @impl true
  def validate(changeset, _opts, _ctx) do
    slot = changeset.data
    candidate_id = Ash.Changeset.get_argument(changeset, :candidate_id)

    with {:ok, candidate} <- Common.candidate!(slot, candidate_id),
         {:ok, disposition} <- Common.disposition(candidate) do
      if disposition == :approved do
        :ok
      else
        Refuse.refuse({:not_approved, disposition})
      end
    else
      {:error, reason} -> Refuse.refuse(reason)
    end
  end
end
