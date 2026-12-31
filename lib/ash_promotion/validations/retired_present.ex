defmodule AshPromotion.Validations.RetiredPresent do
  @moduledoc """
  I5: `:rollback`/`:demote_by_guard`/`:purge` need a retired candidate; a
  released one refuses rollback with `{:retired_released, id}`.
  """

  use Ash.Resource.Validation

  alias AshPromotion.Validations.Common
  alias AshPromotion.Validations.ShadowFree, as: Refuse

  @impl true
  def validate(changeset, _opts, _ctx) do
    slot = changeset.data

    case slot.retired_candidate_id do
      nil ->
        Refuse.refuse({:unexpected_status, :slot, :no_retired})

      retired_id ->
        check_retired(slot, retired_id)
    end
  end

  defp check_retired(slot, retired_id) do
    case Common.candidate!(slot, retired_id) do
      {:ok, retired} ->
        case retired.status do
          :retired -> :ok
          :released -> Refuse.refuse({:retired_released, retired_id})
          other -> Refuse.refuse({:unexpected_status, :candidate, other})
        end

      {:error, reason} ->
        Refuse.refuse(reason)
    end
  end
end
