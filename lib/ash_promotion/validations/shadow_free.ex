defmodule AshPromotion.Validations.ShadowFree do
  @moduledoc "I1: one shadow per slot — `:build_shadow` refuses when the pointer is taken."

  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _ctx) do
    if is_nil(changeset.data.shadow_candidate_id) do
      :ok
    else
      refuse({:unexpected_status, :slot, :shadow_present})
    end
  end

  @doc false
  def refuse(reason), do: {:error, AshPromotion.Error.exception(reason: reason)}
end
