defmodule AshPromotion.Validations.EvidenceFresh do
  @moduledoc """
  I3: evidence is keyed to hashes. Before a promote:

    * the candidate was verified — `prepared_hash` equals the artifact's
      content hash (a changed artifact is `{:stale, :candidate_changed}`);
    * the release manifest still reports the digest the candidate was proposed
      under (`{:stale, :manifest_changed}`), when a manifest is configured;
    * the shadow run's journal digest still recomputes over the seam rows it
      consumed (`{:stale, :journal_changed}`) — the rows were not rewritten.
  """

  use Ash.Resource.Validation

  alias AshPromotion.Validations.Common

  require Ash.Query
  alias AshPromotion.Validations.ShadowFree, as: Refuse

  import Ash.Expr, only: [expr: 1]

  @impl true
  def validate(changeset, _opts, _ctx) do
    slot = changeset.data
    candidate_id = Ash.Changeset.get_argument(changeset, :candidate_id)

    with {:ok, candidate} <- Common.candidate!(slot, candidate_id),
         :ok <- verified?(candidate),
         :ok <- manifest_fresh?(candidate),
         {:ok, run} <- newest_passing_run(slot, candidate),
         :ok <- journal_fresh?(slot, run) do
      :ok
    else
      {:error, reason} -> Refuse.refuse(reason)
    end
  end

  defp verified?(candidate) do
    if candidate.prepared_hash == candidate.artifact["content_hash"] do
      :ok
    else
      {:error, {:stale, :candidate_changed}}
    end
  end

  defp manifest_fresh?(candidate) do
    case AshPromotion.Info.release_manifest() do
      {:ok, manifest} -> manifest_matches(candidate, manifest)
      :error -> :ok
    end
  end

  defp manifest_matches(candidate, manifest) do
    if is_nil(candidate.manifest_digest) do
      :ok
    else
      active = manifest.active(candidate.kind, %{candidate: candidate})

      if active == candidate.manifest_digest do
        :ok
      else
        {:error, {:stale, :manifest_changed}}
      end
    end
  end

  defp newest_passing_run(slot, candidate) do
    candidate_id = candidate.id
    candidate_hash = candidate.artifact["content_hash"]
    contract_digest = slot.contract_digest

    AshPromotion.Info.shadow_run()
    |> Ash.Query.new()
    |> Ash.Query.filter(
      expr(
        candidate_id == ^candidate_id and candidate_hash == ^candidate_hash and
          contract_digest == ^contract_digest and complete == true
      )
    )
    |> Ash.Query.sort(started_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
  end

  defp journal_fresh?(_slot, nil), do: {:error, {:no_shadow_run, :evidence}}

  defp journal_fresh?(slot, run) do
    journal = run.journal || %{}

    with %{
           "from_epoch" => from_epoch,
           "from_seq" => from_seq,
           "to_epoch" => to_epoch,
           "to_seq" => to_seq,
           "digest" => digest,
           "n" => n
         } <- journal,
         {:ok, rows} <- seam_rows(slot, from_epoch, from_seq, to_epoch, to_seq),
         true <- length(rows) == n,
         true <- AshPromotion.ShadowRunner.journal_digest(rows) == digest do
      :ok
    else
      _ -> {:error, {:stale, :journal_changed}}
    end
  end

  defp seam_rows(slot, from_epoch, from_seq, to_epoch, to_seq) do
    slot_id = slot.id

    AshPromotion.Info.seam_row()
    |> Ash.Query.new()
    |> Ash.Query.filter(
      expr(
        slot_id == ^slot_id and
          (epoch > ^from_epoch or (epoch == ^from_epoch and seq >= ^from_seq)) and
          (epoch < ^to_epoch or (epoch == ^to_epoch and seq <= ^to_seq))
      )
    )
    |> Ash.read(authorize?: false)
  end
end
