defmodule AshPromotion.Proposal do
  @moduledoc """
  The seam to the host's proposal records (the ADR-0079-shaped axes: `check`,
  `freshness`, `disposition`). The package never reads a proposal table itself;
  a host binds its own records through `config :ash_promotion, proposal:
  MyApp.Promotion.Proposals`. Unbound, every check is `:unchecked` and nothing
  can be promoted.
  """

  @typedoc "`unchecked | passed | failed | errored | incomplete`"
  @type check :: :unchecked | :passed | :failed | :errored | :incomplete

  @callback check(ref :: map(), ctx :: map()) ::
              {:ok, check(), code :: String.t() | nil} | {:error, reason :: term()}

  @callback disposition(ref :: map(), ctx :: map()) ::
              {:ok, atom()} | {:error, reason :: term()}

  @callback record_check(
              ref :: map(),
              check :: check(),
              code :: String.t() | nil,
              evidence_ref :: term(),
              ctx :: map()
            ) ::
              :ok | {:error, reason :: term()}
end
