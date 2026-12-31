defmodule Promotion.Test.Acts do
  @moduledoc """
  Thin wrappers over the slot acts that unwrap `AshPromotion.Error` so tests
  assert the refusal tuples directly: every act returns `{:ok, record}` or
  `{:error, refusal_tuple}`.
  """

  alias AshPromotion.Error
  alias Promotion.Test.{Candidate, ShadowRun, Slot}

  def open_slot!(key, contract \\ %{}, attrs \\ %{}) do
    Ash.create!(
      Slot,
      Map.merge(
        %{
          key: key,
          contract: contract,
          residual_route: %{"kind" => :human_verdict, "target" => "test.verdict"}
        },
        Map.new(attrs)
      ),
      action: :open,
      authorize?: false
    )
  end

  def propose!(slot, opts \\ []) do
    n = System.unique_integer([:positive])

    Ash.create!(
      Candidate,
      %{
        slot_id: slot.id,
        kind: opts[:kind] || :model,
        artifact: artifact(slot, n, opts),
        claim: opts[:claim] || :equivalent,
        decoder: opts[:decoder] || Promotion.Test.Decoder,
        decoder_opts: opts[:decoder_opts] || %{},
        proposal: proposal(n, opts),
        parent_candidate_id: opts[:parent],
        needs: opts[:needs] || [],
        acceptance: opts[:acceptance],
        manifest_digest: opts[:manifest_digest]
      },
      action: :propose,
      authorize?: false
    )
  end

  defp artifact(slot, n, opts) do
    %{
      "type" => opts[:type] || "model_profile",
      "key" => opts[:artifact_key] || slot.key,
      "version" => n,
      "content_hash" => opts[:hash] || "hash-#{n}",
      "locator" => opts[:locator] || %{"answers" => %{"__unknown__" => true}}
    }
  end

  defp proposal(n, opts) do
    %{
      "resource" => "test.Proposal",
      "id" => opts[:proposal_id] || "p-#{n}",
      "digest" => "digest-#{n}"
    }
  end

  def verify(candidate) do
    unwrap(Ash.update(candidate, %{}, action: :verify, authorize?: false))
  end

  def build_shadow(slot, candidate) do
    unwrap(
      Ash.update(slot, %{candidate_id: candidate.id}, action: :build_shadow, authorize?: false)
    )
  end

  def promote(slot, candidate, opts \\ []) do
    unwrap(
      Ash.update(
        slot,
        %{
          candidate_id: candidate.id,
          guard: opts[:guard],
          promoted_by_id: opts[:by] || nil
        },
        action: :promote,
        authorize?: false
      )
    )
  end

  def rollback(slot, opts \\ []) do
    unwrap(
      Ash.update(slot, %{promoted_by_id: opts[:by] || nil}, action: :rollback, authorize?: false)
    )
  end

  def purge(slot) do
    unwrap(Ash.update(slot, %{}, action: :purge, authorize?: false))
  end

  def demote_by_guard(slot) do
    unwrap(Ash.update(slot, %{}, action: :demote_by_guard, authorize?: false))
  end

  def start_shadow_run!(
        slot,
        candidate,
        journal \\ %{"from_epoch" => 0, "from_seq" => 1, "to_epoch" => 0, "to_seq" => 0, "n" => 0}
      ) do
    Ash.create!(
      ShadowRun,
      %{
        slot_id: slot.id,
        candidate_id: candidate.id,
        candidate_hash: candidate.artifact["content_hash"],
        contract_digest: slot.contract_digest,
        journal: journal,
        mode: :replay
      },
      action: :start,
      authorize?: false
    )
  end

  def complete_shadow_run!(run, counts, gate, opts \\ []) do
    Ash.update!(
      run,
      %{
        counts: counts,
        examples: opts[:examples] || %{diverge: [], unreproducible: []},
        gate: gate,
        gate_reasons: opts[:reasons] || [],
        complete: true,
        journal: Map.merge(run.journal || %{}, %{"digest" => opts[:digest] || "digest"})
      },
      action: :complete,
      authorize?: false
    )
  end

  defp unwrap({:ok, record}), do: {:ok, record}
  defp unwrap({:error, error}), do: Error.from({:error, error})
end
