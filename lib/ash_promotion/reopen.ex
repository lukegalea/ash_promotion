defmodule AshPromotion.Reopen do
  @moduledoc """
  Drift reopens a proposal, never promotes.

  `record_drift/2` writes `check: :incomplete, code: "reopened:drift"` on the
  CURRENT candidate's linked proposal through the `AshPromotion.Proposal`
  behaviour, carrying the slot key, epoch and drift value as the evidence
  ref. The attention entry — the human's residual route acting on the
  reopened proposal — is the host's, not the package's. What proposes next is
  the host's existing machinery; this module files no candidate.

  Idempotent: a proposal whose check already reads
  `{:ok, :incomplete, "reopened:drift"}` is left alone — the sweep runs every
  few minutes and the breach may outlast the reopen. Unbound proposal
  behaviour, no current candidate, or no proposal ref: `{:error, reason}`,
  never a raise.
  """

  alias AshPromotion.Info

  @reopen_code "reopened:drift"

  @spec record_drift(Ash.Resource.record(), map()) :: :ok | {:error, term()}
  def record_drift(slot, ctx \\ %{}) do
    case Info.proposal() do
      {:ok, proposal} -> reopen(slot, proposal, ctx)
      _ -> {:error, :proposal_unbound}
    end
  end

  defp reopen(slot, proposal, ctx) do
    case proposal_ref(slot) do
      {:ok, ref} ->
        already_open? = match?({:ok, :incomplete, @reopen_code}, proposal.check(ref, ctx))

        if already_open? do
          :ok
        else
          proposal.record_check(ref, :incomplete, @reopen_code, evidence(slot), ctx)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp proposal_ref(slot) do
    case current_candidate(slot) do
      nil -> {:error, :no_current_candidate}
      %{proposal: nil} -> {:error, :no_proposal_ref}
      candidate -> {:ok, candidate.proposal}
    end
  end

  defp current_candidate(slot) do
    case slot.current_candidate_id do
      nil ->
        nil

      id ->
        case Ash.get(Info.candidate(), id, authorize?: false) do
          {:ok, candidate} -> candidate
          _error -> nil
        end
    end
  end

  defp evidence(slot) do
    %{
      "slot" => slot.key,
      "epoch" => slot.epoch,
      "drift" => slot.reading && slot.reading["drift"]
    }
  end
end
