# The Beam decoder's fixture module that prepare must refuse: the module
# implements code_change/3, so it is a stateful upgrade, not a stateless
# function seam (see route_v1.exs for the .exs note).
defmodule Promotion.Test.BeamFixture.RouteStateful do
  @moduledoc false

  def route(_payload), do: :routine

  def code_change(_old_vsn, state, _extra), do: {:ok, state}
end
