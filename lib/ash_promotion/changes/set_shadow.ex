defmodule AshPromotion.Changes.SetShadow do
  @moduledoc """
  The slot's `:build_shadow` act (I1): flips the `:draft` candidate to
  `:shadow`, opens the `ShadowRun` keyed to its hash and the contract digest,
  and sets the slot's shadow pointer. One shadow per slot — the validation
  refuses a second, and the candidate's transition refuses anything but
  `:draft`.
  """

  use Ash.Resource.Change

  require Ash.Query

  @impl true
  def change(changeset, _opts, _ctx) do
    candidate_id = Ash.Changeset.get_argument(changeset, :candidate_id)
    slot = changeset.data

    with {:ok, candidate} <- Ash.get(AshPromotion.Info.candidate(), candidate_id, authorize?: false),
         {:ok, shadow_run} <-
           Ash.create(
             AshPromotion.Info.shadow_run(),
             %{
               slot_id: slot.id,
               candidate_id: candidate.id,
               candidate_hash: candidate.artifact["content_hash"],
               contract_digest: slot.contract_digest,
               journal: seam_range(slot),
               mode: :replay
             },
             authorize?: false
           ),
         {:ok, _shadowed} <- Ash.update!(candidate, %{}, action: :build_shadow, authorize?: false) do
      changeset
      |> Ash.Changeset.change_attribute(:shadow_candidate_id, candidate.id)
      |> Ash.Changeset.change_attribute(:shadow_run_id, shadow_run.id)
    else
      {:error, reason} ->
        Ash.Changeset.add_error(changeset, AshPromotion.Error.exception(reason: reason))
    end
  end
end
