defmodule AshPromotion.Changes.Swap do
  @moduledoc """
  The cutover core (invariant I2 re-checks, I4, I5, I7): one conditional update
  per row, inside the slot act's transaction, with in-act status rechecks.

  The candidate reads, decoder activation and candidate flips run in a
  `before_action` hook — they only execute once the action's validations passed
  and the act actually runs — and the slot row's own changes ride the
  epoch-guarded UPDATE.

  Modes:

    * `:promote` — the shadow candidate → `:promote` (`:active`), the current
      candidate → `:demote` (`:retired`); the slot takes `epoch + 1`, the new
      pointers, and the `guard` argument. The decoder is activated
      (`Kind.activate/2`) before any row flips; a device kind switches its bank
      here, and a device activation followed by a failed transaction is caught
      as generation drift by the device contract — never silently.
    * `:rollback` / `:demote_by_guard` — the retired candidate → `:rollback`
      (`:active`), the current → `:demote` (`:retired`); the symmetric swap.
      `:demote_by_guard` records `demoted_by: :guard` on the slot's reading and
      stamps `promoted_by_id: nil` on the re-activated side.

  A concurrent act moves the slot's epoch, so `AshPromotion.Changes.EpochGuard`
  makes this act's own row update match nothing: the loser surfaces
  `{:unexpected_status, :slot, :epoch_changed}` (mapped from
  `Ash.Error.Changes.StaleRecord`). Every nested read re-checks the status it
  expects before updating — the family-lock recheck discipline of
  `AshEvents.Projections.Promotion`, expressed as conditional updates.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, opts, _ctx) do
    mode = Keyword.get(opts, :mode, :promote)

    Ash.Changeset.before_action(changeset, fn changeset ->
      with {:ok, slot_row} <-
             Ash.get(AshPromotion.Info.slot(), changeset.data.id, authorize?: false),
           {:ok, entering} <- entering(slot_row, mode),
           {:ok, outgoing} <- outgoing(slot_row, mode),
           {:ok, prepared} <- AshPromotion.Kind.prepare(entering, slot: slot_row),
           :ok <- activate(entering, prepared, slot_row),
           {:ok, _} <- flip_in(entering, mode, changeset),
           {:ok, _} <- flip_out(outgoing) do
        slot_changes(mode, changeset, entering.id, outgoing && outgoing.id)
      else
        {:error, reason} ->
          Ash.Changeset.add_error(changeset, AshPromotion.Error.exception(reason: reason))

        other ->
          Ash.Changeset.add_error(
            changeset,
            AshPromotion.Error.exception(reason: {:swap_failed, other})
          )
      end
    end)
  end

  defp entering(slot, :promote), do: candidate(slot.shadow_candidate_id, :shadow)

  defp entering(slot, mode) when mode in [:rollback, :demote_by_guard],
    do: candidate(slot.retired_candidate_id, :retired)

  defp outgoing(slot, :promote) do
    case slot.current_candidate_id do
      nil -> {:ok, nil}
      id -> candidate(id, :active)
    end
  end

  defp outgoing(slot, mode) when mode in [:rollback, :demote_by_guard] do
    case slot.current_candidate_id do
      nil -> {:error, {:no_candidate, slot.key}}
      id -> candidate(id, :active)
    end
  end

  defp candidate(nil, _expected), do: {:error, {:no_candidate, nil}}

  defp candidate(candidate_id, expected) do
    with {:ok, candidate} <-
           Ash.get(AshPromotion.Info.candidate(), candidate_id, authorize?: false) do
      if candidate.status == expected do
        {:ok, candidate}
      else
        {:error, {:unexpected_status, :candidate, candidate.status}}
      end
    end
  end

  defp activate(candidate, prepared, slot) do
    case AshPromotion.Kind.decoder(candidate) do
      {:ok, decoder} ->
        if function_exported?(decoder, :activate, 2) do
          decoder.activate(prepared, %{slot: slot, decoder_opts: candidate.decoder_opts})
        else
          :ok
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp flip_in(candidate, :promote, changeset) do
    Ash.update(
      candidate,
      %{promoted_by_id: Ash.Changeset.get_argument(changeset, :promoted_by_id)},
      action: :promote,
      authorize?: false
    )
  end

  defp flip_in(candidate, :rollback, changeset) do
    Ash.update(
      candidate,
      %{promoted_by_id: Ash.Changeset.get_argument(changeset, :promoted_by_id)},
      action: :rollback,
      authorize?: false
    )
  end

  defp flip_in(candidate, :demote_by_guard, _changeset) do
    Ash.update(candidate, %{promoted_by_id: nil}, action: :rollback, authorize?: false)
  end

  defp flip_out(nil), do: {:ok, :none}

  defp flip_out(candidate) do
    Ash.update(candidate, %{}, action: :demote, authorize?: false)
  end

  defp slot_changes(:promote, changeset, entering_id, outgoing_id) do
    changeset
    |> Ash.Changeset.force_change_attribute(:epoch, changeset.data.epoch + 1)
    |> Ash.Changeset.force_change_attribute(:current_candidate_id, entering_id)
    |> Ash.Changeset.force_change_attribute(:shadow_candidate_id, nil)
    |> Ash.Changeset.force_change_attribute(:retired_candidate_id, outgoing_id)
    |> Ash.Changeset.force_change_attribute(:guard, Ash.Changeset.get_argument(changeset, :guard))
  end

  defp slot_changes(mode, changeset, entering_id, outgoing_id)
       when mode in [:rollback, :demote_by_guard] do
    changeset
    |> Ash.Changeset.force_change_attribute(:epoch, changeset.data.epoch + 1)
    |> Ash.Changeset.force_change_attribute(:current_candidate_id, entering_id)
    |> Ash.Changeset.force_change_attribute(:retired_candidate_id, outgoing_id)
    |> then(fn changeset ->
      if mode == :demote_by_guard do
        reading = Map.merge(changeset.data.reading || %{}, %{"demoted_by" => :guard})
        Ash.Changeset.force_change_attribute(changeset, :reading, reading)
      else
        changeset
      end
    end)
  end
end
