defmodule AshPromotion.Sweeps.Purge do
  @moduledoc """
  The soft-purge sweep (`sweep_purge`, cron `*/10 * * * *`): every slot with
  a retired candidate gets one more `:purge` attempt — release at zero
  in-flight references, never a brutal purge (I6).

  A refusal (`{:in_flight, n}` or any other refusal tuple the act carries) is
  `[:ash_promotion, :slot, :purge, :refused]` telemetry plus a
  `Logger.warning`, and the sweep still returns `{:ok, _}` — never a raised
  error, never a failed job. The next tick tries again.
  """

  alias AshPromotion.{Error, Info, Telemetry}

  require Logger

  @spec run(Ash.Resource.record()) ::
          {:ok, :nothing_retired | {:purged, Ash.Resource.record()} | {:refused, term()}}
  def run(slot) do
    case slot.retired_candidate_id do
      nil -> {:ok, :nothing_retired}
      _retired_id -> attempt(slot)
    end
  end

  @doc "Every slot of the host (tenants are host-scoped), read then swept."
  @spec run_all() :: [
          {String.t(), {:ok, :nothing_retired | {:purged, Ash.Resource.record()} | {:refused, term()}}}
        ]
  def run_all do
    Info.slot()
    |> Ash.read!(authorize?: false)
    |> Enum.map(&{&1.key, run(&1)})
  end

  defp attempt(slot) do
    case Ash.update(slot, %{}, action: :purge, authorize?: false) do
      {:ok, purged} ->
        {:ok, {:purged, purged}}

      {:error, error} ->
        refused = refusal(error)

        Telemetry.purge_refused(slot, references(refused))
        Logger.warning("ash_promotion purge sweep: #{slot.key} refused: #{inspect(refused)}")

        {:ok, {:refused, refused}}
    end
  end

  defp refusal(error) do
    case Error.from({:error, error}) do
      {:error, reason} -> reason
      _ -> error
    end
  end

  defp references({:in_flight, n}) when is_integer(n) and n >= 0, do: n
  defp references(_other), do: 0
end
