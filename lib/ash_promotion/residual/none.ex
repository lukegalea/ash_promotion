defmodule AshPromotion.Residual.None do
  @moduledoc "The default residual route: an unknown stays unknown (I9)."

  @behaviour AshPromotion.Residual

  @impl true
  def route(_route, _packet, _ctx), do: {:unknown, nil}
end
