defmodule AshPromotion.Changes.SetShadow do
  @moduledoc """
  The slot's `:build_shadow` act (I1): flips the `:draft` candidate to
  `:shadow`, opens the `ShadowRun` keyed to its hash and the contract digest,
  and sets the slot's shadow pointer. One shadow per slot — the validation
  refuses a second, and the candidate's transition refuses anything but
  `:draft`.

  The run creation and the candidate flip run in a `before_action` hook: they
  only execute once the act's validations passed.
  """

  use Ash.Resource.Change

  require Ash.Query

  @impl true
  def change(changeset, _opts, _ctx) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      candidate_id = Ash.Changeset.get_argument(changeset, :candidate_id)
      slot = changeset.data

      with {:ok, candidate} <-
             Ash.get(AshPromotion.Info.candidate(), candidate_id, authorize?: false),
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
               action: :start,
               authorize?: false
             ),
           {:ok, _shadowed} <-
             Ash.update(candidate, %{}, action: :build_shadow, authorize?: false) do
        changeset
        |> Ash.Changeset.force_change_attribute(:shadow_candidate_id, candidate.id)
        |> Ash.Changeset.force_change_attribute(:shadow_run_id, shadow_run.id)
      else
        {:error, reason} ->
          Ash.Changeset.add_error(changeset, AshPromotion.Error.exception(reason: reason))
      end
    end)
  end

  # The replay range the run will consume: the slot's whole recorded seam so
  # far (first row through the last), as bounds + count. The digest is written
  # by the replay itself; EvidenceFresh recomputes it at promote time.
  defp seam_range(slot) do
    seam_row = AshPromotion.Info.seam_row()
    slot_id = slot.id

    first =
      seam_row
      |> Ash.Query.new()
      |> Ash.Query.filter(slot_id == ^slot_id)
      |> Ash.Query.sort(epoch: :asc, seq: :asc)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(authorize?: false)

    last =
      seam_row
      |> Ash.Query.new()
      |> Ash.Query.filter(slot_id == ^slot_id)
      |> Ash.Query.sort(epoch: :desc, seq: :desc)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(authorize?: false)

    if first && last do
      from_epoch = first.epoch
      from_seq = first.seq
      to_epoch = last.epoch
      to_seq = last.seq

      n =
        seam_row
        |> Ash.Query.new()
        |> Ash.Query.filter(
          slot_id == ^slot_id and
            (epoch > ^from_epoch or (epoch == ^from_epoch and seq >= ^from_seq)) and
            (epoch < ^to_epoch or (epoch == ^to_epoch and seq <= ^to_seq))
        )
        |> Ash.count!(authorize?: false)

      %{
        "from_epoch" => from_epoch,
        "from_seq" => from_seq,
        "to_epoch" => to_epoch,
        "to_seq" => to_seq,
        "n" => n
      }
    else
      %{
        "from_epoch" => slot.epoch,
        "from_seq" => 1,
        "to_epoch" => slot.epoch,
        "to_seq" => 0,
        "n" => 0
      }
    end
  end
end
