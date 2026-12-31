# The Beam decoder's fixture module, v1: a pure function seam.
#
# The .exs extension is deliberate: Mix compiles every .ex under
# test/support (elixirc_paths), and v1 and v2 are two definitions of one
# module — they are compiled to beam bytes at test time instead
# (Promotion.Test.Peers), one artifact version each.
defmodule Promotion.Test.BeamFixture.Route do
  @moduledoc false

  def route(%{"amount_cents" => cents}) when is_integer(cents) and cents >= 10_000,
    do: :review

  def route(%{"amount_cents" => cents}) when is_integer(cents), do: :routine
  def route(_payload), do: :unknown

  @doc """
  Parks the caller inside this module's code — the old-code holder the
  purge tests need (`:erlang.check_process_code/3` sees it only once a
  newer version of the module has been loaded over it).
  """
  def park do
    receive do
      :go -> :done
    end
  end
end
