defmodule AshPromotion.Residual do
  @moduledoc """
  The route a slot's `:unknown` takes (invariant I9 — never coerced).

  Configure the host implementation with `config :ash_promotion, residual:
  MyApp.Residual`. The default, `AshPromotion.Residual.None`, answers
  `{:unknown, nil}` — the ask stays unknown.
  """

  @callback route(route :: map(), packet :: AshPromotion.Packet.t(), ctx :: map()) ::
              {:answered, value :: term(), ref :: term()}
              | {:unknown, ref :: term()}
              | {:error, reason :: term()}
end
