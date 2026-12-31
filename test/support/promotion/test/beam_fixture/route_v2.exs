# The Beam decoder's fixture module, v2: the same seam with a fast path.
#
# Same module name as v1 (the two-version story is one module name with two
# versions); answers identical to v1 on every payload without a "lane" —
# the fixture corpus never sends one, so v2 is equivalent to v1 on it. With
# `"lane" => "fast"` and 100_000 cents or more, v2 answers :routine where v1
# answers :review — the observable that proves which version is loaded.
# The .exs extension keeps Mix's elixirc_paths from compiling both files.
defmodule Promotion.Test.BeamFixture.Route do
  @moduledoc false

  def route(%{"amount_cents" => cents} = payload)
      when is_integer(cents) and cents >= 100_000 do
    if fast_lane?(payload), do: :routine, else: :review
  end

  def route(%{"amount_cents" => cents}) when is_integer(cents) and cents >= 10_000,
    do: :review

  def route(%{"amount_cents" => cents}) when is_integer(cents), do: :routine
  def route(_payload), do: :unknown

  @doc "Parks the caller inside this module's code (see route_v1.exs)."
  def park do
    receive do
      :go -> :done
    end
  end

  defp fast_lane?(%{"lane" => "fast"}), do: true
  defp fast_lane?(_payload), do: false
end
