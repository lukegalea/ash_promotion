defmodule AshPromotion.Validations.CheckPassed do
  @moduledoc "I1: the linked proposal's check must be `:passed` before shadowing."

  use Ash.Resource.Validation

  alias AshPromotion.Validations.Common
  alias AshPromotion.Validations.ShadowFree, as: Refuse

  @impl true
  def validate(changeset, _opts, _ctx) do
    slot = changeset.data
    candidate_id = Ash.Changeset.get_argument(changeset, :candidate_id)

    with {:ok, candidate} <- Common.candidate!(slot, candidate_id),
         {:ok, check, _code} <- Common.check(candidate) do
      if check == :passed do
        :ok
      else
        Refuse.refuse({:check_not_passed, check})
      end
    else
      {:error, reason} -> Refuse.refuse(reason)
    end
  end
end
