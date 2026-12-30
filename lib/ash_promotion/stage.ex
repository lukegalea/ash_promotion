defmodule AshPromotion.Stage do
  @moduledoc """
  Where a slot and its candidate stand, as a pure projection — never stored as a
  state machine. Positions: `:observed` (no candidate: the slot's reading is the
  stage), `:proposed`, `:verified` (proposal check `:passed`), `:shadow`,
  `:active`, `:retired`, `:released`, `:withdrawn`.
  """

  @type position ::
          :observed
          | :proposed
          | :verified
          | :shadow
          | :active
          | :retired
          | :released
          | :withdrawn

  @spec of(Ash.Resource.record(), Ash.Resource.record() | nil) :: position()
  def of(_slot, nil), do: :observed

  def of(_slot, candidate) do
    case candidate.status do
      :draft ->
        if verified?(candidate), do: :verified, else: :proposed

      other when other in [:shadow, :active, :retired, :released, :withdrawn] ->
        other
    end
  end

  defp verified?(candidate) do
    candidate.prepared_hash != nil and
      candidate.prepared_hash == candidate.artifact["content_hash"]
  end
end
