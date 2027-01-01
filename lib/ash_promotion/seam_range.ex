defmodule AshPromotion.SeamRange do
  @moduledoc """
  The one definition of "the seam rows of a slot between two positions".

  A position is the pair `(epoch, seq)`, and sequence numbers start again in each
  epoch. A range is therefore bounded on the pair, both ends included. Bounding
  `epoch` and `seq` apart drops rows from any range that crosses an epoch: from
  `(0, 5)` to `(1, 2)` it asks for a `seq` that is at least 5 and at most 2.

  The count a run opens with, the rows a replay reads and the rows a promote
  checks for freshness all come from here, so they cannot disagree.
  """

  require Ash.Query

  @type bounds :: %{
          from_epoch: integer(),
          from_seq: integer(),
          to_epoch: integer(),
          to_seq: integer()
        }

  @doc "Limits `query`, over the host's seam row resource, to one slot's rows within `bounds`."
  @spec within(Ash.Query.t() | module(), String.t(), bounds()) :: Ash.Query.t()
  def within(query, slot_id, %{
        from_epoch: from_epoch,
        from_seq: from_seq,
        to_epoch: to_epoch,
        to_seq: to_seq
      }) do
    Ash.Query.filter(
      query,
      slot_id == ^slot_id and
        (epoch > ^from_epoch or (epoch == ^from_epoch and seq >= ^from_seq)) and
        (epoch < ^to_epoch or (epoch == ^to_epoch and seq <= ^to_seq))
    )
  end

  @doc """
  The rows a run's `journal` names, in position order, or `{:error, :missing_bounds}`
  when it names none.
  """
  @spec rows(String.t(), map() | nil) :: {:ok, [Ash.Resource.record()]} | {:error, term()}
  def rows(slot_id, %{
        "from_epoch" => from_epoch,
        "from_seq" => from_seq,
        "to_epoch" => to_epoch,
        "to_seq" => to_seq
      }) do
    AshPromotion.Info.seam_row()
    |> within(slot_id, %{
      from_epoch: from_epoch,
      from_seq: from_seq,
      to_epoch: to_epoch,
      to_seq: to_seq
    })
    |> Ash.Query.sort(epoch: :asc, seq: :asc)
    |> Ash.read(authorize?: false)
  end

  def rows(_slot_id, _journal), do: {:error, :missing_bounds}
end
