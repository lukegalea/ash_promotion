defmodule AshPromotion.Sweeps.Trim do
  @moduledoc """
  The journal cap sweep (`sweep_trim`, cron `*/10 * * * *`): when a slot's
  seam row count exceeds `journal["max_rows"]`, the oldest rows — lowest
  `epoch`, then lowest `seq` — are deleted down to the cap.

  The delete is one `Ash.bulk_destroy/4` over the `SeamRow` fragment's
  `:trim` action on the selected ids (`id in ^ids`), so it compiles to a
  single statement per batch and honours the same action surface a host's
  policies wrap. The read of the current candidate's recent window never
  needs more than the cap: the reading sweep's fetch is bounded separately.
  """

  alias AshPromotion.Info

  require Ash.Query

  @default_max_rows 5000

  @spec run(Ash.Resource.record()) ::
          {:ok, :within_cap | {:trimmed, pos_integer()}} | {:error, term()}
  def run(slot) do
    seam_row = Info.seam_row()
    max_rows = max_rows(slot)

    with {:ok, count} <-
           Ash.count(Ash.Query.filter(seam_row, slot_id == ^slot.id), authorize?: false) do
      case count - max_rows do
        excess when excess <= 0 -> {:ok, :within_cap}
        excess -> trim_oldest(seam_row, slot, excess)
      end
    end
  end

  @doc "Every slot of the host (tenants are host-scoped), read then swept."
  @spec run_all() :: [
          {String.t(), {:ok, :within_cap | {:trimmed, pos_integer()}} | {:error, term()}}
        ]
  def run_all do
    Info.slot()
    |> Ash.read!(authorize?: false)
    |> Enum.map(&{&1.key, run(&1)})
  end

  defp trim_oldest(seam_row, slot, excess) do
    oldest =
      seam_row
      |> Ash.Query.filter(slot_id == ^slot.id)
      |> Ash.Query.sort(epoch: :asc, seq: :asc)
      |> Ash.Query.select([:id])
      |> Ash.Query.limit(excess)
      |> Ash.read!(authorize?: false)

    ids = Enum.map(oldest, & &1.id)

    case Ash.bulk_destroy(seam_row |> Ash.Query.filter(id in ^ids), :trim, %{}, authorize?: false) do
      %Ash.BulkResult{status: :success} -> {:ok, {:trimmed, length(ids)}}
      %Ash.BulkResult{status: :error, errors: errors} -> {:error, errors}
    end
  end

  defp max_rows(slot) do
    slot.journal
    |> Kernel.||(%{})
    |> Map.get("max_rows", @default_max_rows)
  end
end
