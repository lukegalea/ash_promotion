defmodule AshPromotion.Validations.GatePassed do
  @moduledoc """
  I2: a complete `ShadowRun` for this exact candidate hash under this contract
  digest must have `gate: :pass`. A run keyed to another hash or digest is not
  evidence for this candidate (I3's keying rule; the freshness itself is
  `AshPromotion.Validations.EvidenceFresh`).
  """

  use Ash.Resource.Validation

  alias AshPromotion.Validations.Common

  require Ash.Query
  alias AshPromotion.Validations.ShadowFree, as: Refuse

  @impl true
  def validate(changeset, _opts, _ctx) do
    slot = changeset.data
    candidate_id = Ash.Changeset.get_argument(changeset, :candidate_id)

    case Common.candidate!(slot, candidate_id) do
      {:ok, candidate} -> passing_run(slot, candidate)
      {:error, reason} -> Refuse.refuse(reason)
    end
  end

  defp passing_run(slot, candidate) do
    shadow_run_resource = AshPromotion.Info.shadow_run()
    candidate_id_value = candidate.id
    candidate_hash = candidate.artifact["content_hash"]
    contract_digest = slot.contract_digest

    shadow_run_resource
    |> Ash.Query.new()
    |> Ash.Query.filter(
      candidate_id == ^candidate_id_value and candidate_hash == ^candidate_hash and
        contract_digest == ^contract_digest and complete == true
    )
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} ->
        Refuse.refuse({:no_shadow_run, {candidate.id, candidate.artifact["content_hash"]}})

      {:ok, run} ->
        if run.gate == :pass do
          :ok
        else
          Refuse.refuse({:gate, run.gate})
        end

      {:error, reason} ->
        Refuse.refuse(reason)
    end
  end
end
