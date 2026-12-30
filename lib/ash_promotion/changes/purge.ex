defmodule AshPromotion.Changes.Purge do
  @moduledoc """
  The slot's `:purge` act (I6): release the retired candidate's artifact
  (`Kind.release/2` — soft, refused at in flight), flip it `:retired →
  :released`, and clear the retired pointer. Never a brutal purge.

  The release work runs in a `before_action` hook: it only executes once the
  act's validations (a retired candidate present, zero in flight) passed.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _ctx) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      slot = changeset.data

      with {:ok, candidate} <-
             Ash.get(AshPromotion.Info.candidate(), slot.retired_candidate_id, authorize?: false),
           {:ok, prepared} <- AshPromotion.Kind.prepare(candidate, slot: slot),
           {:ok, decoder} <- AshPromotion.Kind.decoder(candidate),
           :ok <- soft_release(candidate, prepared, decoder, slot),
           {:ok, _released} <- Ash.update(candidate, %{}, action: :purge, authorize?: false) do
        Ash.Changeset.force_change_attribute(changeset, :retired_candidate_id, nil)
      else
        {:error, reason} ->
          Ash.Changeset.add_error(changeset, AshPromotion.Error.exception(reason: reason))
      end
    end)
  end

  defp soft_release(candidate, prepared, decoder, slot) do
    case decoder.release(prepared, %{
           slot: slot,
           candidate: candidate,
           decoder_opts: candidate.decoder_opts
         }) do
      :ok -> :ok
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end
end
