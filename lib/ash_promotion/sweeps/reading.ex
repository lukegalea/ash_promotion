defmodule AshPromotion.Sweeps.Reading do
  @moduledoc """
  The observe sweep (`sweep_reading`, cron `*/5 * * * *`): recompute the
  slot's reading over its recent seam window, then act — machinery only,
  never a promotion.

  * **Window** — the rows of the slot's CURRENT epoch, last N by `seq` desc
    where N = `min(journal["max_rows"], 1000)`. The guard window (the last
    `guard["window"]` rows of the same fetch) rides along.
  * **Record** — `Reading.compute/2` over the window, stored through
    `:record_reading` (string-keyed, as it round-trips through JSONB) and
    announced on `[:ash_promotion, :reading, :computed]`.
  * **Guard breach** — the guard window's `unknown_share` exceeds
    `guard["max_unknown_share"]`: while the retired candidate is unreleased
    the sweep demotes by guard (rollback semantics; the swap records
    `reading["demoted_by"] == "guard"`); once the retired is released there
    is nothing to demote to, so the reading only gains
    `reading["guard_breached"] == true`.
  * **Drift** — when `slot.drift_max` is set and the reading's shadow drift
    exceeds it, the sweep reopens the current candidate's proposal through
    `AshPromotion.Reopen.record_drift/2`. Drift never promotes anything.

  The result names what happened: `%{reading: reading, guard: tag, reopen:
  tag}` — `guard` is `:none | :within | :demoted | :flagged` (the reading in
  the result is the computed one; after a demote the stored reading is the
  swap's marker), `reopen` is `:none | :ok | {:error, reason}`.
  """

  alias AshPromotion.{Info, Reading, Reopen, Telemetry}

  require Ash.Query

  @cap 1000
  @default_max_rows 5000

  @spec run(Ash.Resource.record()) :: {:ok, map()} | {:error, term()}
  def run(slot) do
    limit = reading_limit(slot)
    rows = window_rows(slot, max(limit, guard_window(slot)))
    reading = string_keys(Reading.compute(Enum.take(rows, limit), slot.reading))

    with {:ok, slot} <-
           Ash.update(slot, %{reading: reading}, action: :record_reading, authorize?: false) do
      Telemetry.reading_computed(slot, reading)

      with {:ok, slot, guard} <- act_on_guard(slot, rows),
           {_slot, reopen} <- reopen_on_drift(slot, reading) do
        {:ok, %{reading: reading, guard: guard, reopen: reopen}}
      end
    end
  end

  @doc "Every slot of the host (tenants are host-scoped), read then swept."
  @spec run_all() :: [{String.t(), {:ok, map()} | {:error, term()}}]
  def run_all do
    Info.slot()
    |> Ash.read!(authorize?: false)
    |> Enum.map(&{&1.key, run(&1)})
  end

  # One guard outcome: {:ok, slot, :none | :within | :demoted | :flagged}, or
  # {:error, reason} when the demote or the flag write is refused.
  defp act_on_guard(slot, rows) do
    cond do
      no_guard?(slot) ->
        {:ok, slot, :none}

      not breached?(slot.guard, rows) ->
        {:ok, slot, :within}

      is_nil(slot.retired_candidate_id) ->
        flag(slot)

      true ->
        demote(slot)
    end
  end

  defp no_guard?(slot), do: is_nil(slot.guard) or is_nil(slot.guard["max_unknown_share"])

  # "Exceeds": strict. The guard window is the last `guard["window"]` rows of
  # the current epoch — what is there is what it measures.
  defp breached?(guard, rows) do
    window = Enum.take(rows, guard["window"] || @cap)

    Reading.compute(window, nil).unknown_share > guard["max_unknown_share"]
  end

  defp demote(slot) do
    case Ash.update(slot, %{}, action: :demote_by_guard, authorize?: false) do
      {:ok, demoted} ->
        {:ok, demoted, :demoted}

      {:error, error} ->
        {:error, reason(error)}
    end
  end

  defp flag(slot) do
    flagged = Map.put(slot.reading || %{}, "guard_breached", true)

    case Ash.update(slot, %{reading: flagged}, action: :record_reading, authorize?: false) do
      {:ok, slot} ->
        {:ok, slot, :flagged}

      {:error, error} ->
        {:error, reason(error)}
    end
  end

  defp reopen_on_drift(slot, reading) do
    drift = reading["drift"]

    if is_nil(slot.drift_max) or is_nil(drift) or drift <= slot.drift_max do
      {slot, :none}
    else
      {slot, Reopen.record_drift(slot)}
    end
  end

  defp reading_limit(slot) do
    slot.journal
    |> Kernel.||(%{})
    |> Map.get("max_rows", @default_max_rows)
    |> min(@cap)
  end

  defp guard_window(slot) do
    case slot.guard do
      %{"window" => window} when is_integer(window) and window > 0 -> window
      _ -> 0
    end
  end

  # The CURRENT epoch only: rows of an earlier epoch belong to the candidate
  # that served them, not to this reading.
  defp window_rows(slot, limit) do
    Info.seam_row()
    |> Ash.Query.filter(slot_id == ^slot.id and epoch == ^slot.epoch)
    |> Ash.Query.sort(seq: :desc)
    |> Ash.Query.limit(limit)
    |> Ash.Query.select([:result, :shadow, :latency_us])
    |> Ash.read!(authorize?: false)
  end

  # `Reading.compute/2` names the values for the term; the slot stores what
  # JSONB round-trips — string keys.
  defp string_keys(reading), do: Map.new(reading, fn {k, v} -> {to_string(k), v} end)

  defp reason(error) do
    {:error, reason} = AshPromotion.Error.from({:error, error})
    reason
  end
end
