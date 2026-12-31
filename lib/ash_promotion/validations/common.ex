defmodule AshPromotion.Validations.Common do
  @moduledoc false
  # Shared reads for the slot validations: the candidate row, and the two
  # proposal-behaviour reads (check, disposition). The package never reads a
  # proposal table itself.

  @spec candidate!(Ash.Resource.record(), Ash.UUID.t()) ::
          {:ok, Ash.Resource.record()} | {:error, term()}
  def candidate!(slot, candidate_id) do
    case Ash.get(AshPromotion.Info.candidate(), candidate_id, authorize?: false) do
      {:ok, candidate} ->
        if candidate.slot_id == slot.id do
          {:ok, candidate}
        else
          {:error, {:candidate_not_in_slot, candidate_id}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp proposal_module do
    case AshPromotion.Info.proposal() do
      {:ok, module} -> {:ok, module}
      {:ok, module, _opts} -> {:ok, module}
      :error -> :error
    end
  end

  @spec check(Ash.Resource.record()) :: {:ok, atom(), String.t() | nil} | {:error, term()}
  def check(candidate) do
    case proposal_module() do
      {:ok, proposals} ->
        case proposals.check(candidate.proposal, %{candidate: candidate}) do
          {:ok, check, code} -> {:ok, check, code}
          {:error, reason} -> {:error, reason}
          other -> {:error, {:proposal_bad_return, other}}
        end

      :error ->
        # No proposal behaviour bound: the check is unknown, never a pass.
        {:ok, :unchecked, nil}
    end
  end

  @spec disposition(Ash.Resource.record()) :: {:ok, atom()} | {:error, term()}
  def disposition(candidate) do
    case proposal_module() do
      {:ok, proposals} ->
        case proposals.disposition(candidate.proposal, %{candidate: candidate}) do
          {:ok, disposition} -> {:ok, disposition}
          {:error, reason} -> {:error, reason}
          other -> {:error, {:proposal_bad_return, other}}
        end

      :error ->
        {:ok, :unbound}
    end
  end
end
