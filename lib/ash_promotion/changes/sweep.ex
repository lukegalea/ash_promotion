defmodule AshPromotion.Changes.Sweep do
  @moduledoc """
  Runs one of the scheduled sweeps (`:reading | :purge | :trim`) for the slot
  inside the sweep action the fragment's `ash_oban` trigger calls — the same
  entry a host or a test calls directly.

  The sweep runs in the action's transaction. A purge refusal is swallowed by
  `AshPromotion.Sweeps.Purge` (telemetry, never an error); any other sweep
  failure fails the action, which fails the job — the next cron tick retries.

  The action returns the slot as it was when the sweep started; the sweep's
  writes are on the stored row (re-read to see them).
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, opts, _ctx) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      case sweep(opts[:sweep]).run(changeset.data) do
        {:ok, _outcome} ->
          changeset

        {:error, reason} ->
          Ash.Changeset.add_error(changeset, AshPromotion.Error.exception(reason: reason))
      end
    end)
  end

  defp sweep(:reading), do: AshPromotion.Sweeps.Reading
  defp sweep(:purge), do: AshPromotion.Sweeps.Purge
  defp sweep(:trim), do: AshPromotion.Sweeps.Trim
end
