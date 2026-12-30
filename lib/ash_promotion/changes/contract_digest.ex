defmodule AshPromotion.Changes.ContractDigest do
  @moduledoc """
  Stamps `contract_digest` — the RFC 8785 canonical-JSON sha256 of `contract` —
  on `:open`. Evidence (shadow runs, checks) keyed under another digest is stale
  (I3); a host action that mutates `contract` must stamp this change too.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _ctx) do
    contract = Ash.Changeset.get_attribute(changeset, :contract) || %{}
    Ash.Changeset.force_change_attribute(changeset, :contract_digest, digest(contract))
  end

  @doc "The canonical-JSON sha256 hex digest of a contract map."
  @spec digest(map()) :: String.t()
  def digest(contract) do
    :crypto.hash(:sha256, Jcs.encode(contract)) |> Base.encode16(case: :lower)
  end
end
