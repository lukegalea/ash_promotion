defmodule AshPromotion.Reading do
  @moduledoc """
  The observe reading of a slot, computed from its seam rows — a pure function,
  stored on the slot by the reading sweep (`record_reading`).

    * `asks` — rows in the window
    * `unknown_share` — asks the current candidate left unknown
    * `residual_share` — asks the residual route settled (or refused)
    * `p50_us` / `p99_us` — latency percentiles
    * `left_shift` — the settled-without-residual share of asks: how much of
      the slot's traffic no longer needs the expensive instrument
    * `drift` — the share of shadow comparisons that diverged, when any ran
  """

  @spec compute([Ash.Resource.record()], map() | nil) :: map()
  def compute([], _prev) do
    %{
      asks: 0,
      unknown_share: 0.0,
      residual_share: 0.0,
      p50_us: nil,
      p99_us: nil,
      left_shift: 0.0,
      drift: nil
    }
  end

  def compute(rows, _prev) do
    n = length(rows)
    unknown = count(rows, &unknown?/1)
    residual = count(rows, &residual?/1)
    settled = count(rows, &settled?/1)

    latencies =
      rows |> Enum.map(&Map.get(&1, :latency_us)) |> Enum.reject(&is_nil/1) |> Enum.sort()

    diverged = count(rows, &diverged?/1)
    shadowed = count(rows, &shadowed?/1)

    %{
      asks: n,
      unknown_share: share(unknown, n),
      residual_share: share(residual, n),
      p50_us: percentile(latencies, 0.50),
      p99_us: percentile(latencies, 0.99),
      left_shift: share(settled, n),
      drift: if(shadowed > 0, do: share(diverged, shadowed), else: nil)
    }
  end

  defp count(rows, pred), do: Enum.count(rows, pred)

  defp unknown?(row), do: Map.get(row.result || %{}, "status") == "unknown"

  defp residual?(row), do: Map.get(row.result || %{}, "residual") != nil

  # Settled without residual: the current candidate itself answered — a
  # residual-answered row is traffic the expensive instrument still owns.
  defp settled?(row) do
    result = row.result || %{}
    result["status"] == "answered" and is_nil(result["residual"])
  end

  defp shadowed?(row), do: not is_nil(Map.get(row, :shadow))

  defp diverged?(row) do
    case row.shadow do
      %{"result" => %{"diff" => true}} -> true
      _ -> false
    end
  end

  defp share(_count, 0), do: 0.0
  defp share(count, n), do: count / n

  defp percentile([], _p), do: nil

  defp percentile(sorted, p) do
    index = trunc(p * (length(sorted) - 1))
    Enum.at(sorted, index)
  end
end
