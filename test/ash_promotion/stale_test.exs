defmodule AshPromotion.StaleTest.Manifest do
  @moduledoc """
  A scripted release manifest for the staleness test: the digest it reports is
  switched by the test through `set/1`. Shaped as `AshAgent.ReleaseManifest`
  (`active/2`) without depending on `ash_agent`.
  """

  def set(digest), do: :persistent_term.put({__MODULE__, :digest}, digest)

  def active(_kind, _ctx), do: :persistent_term.get({__MODULE__, :digest}, "digest-1")
end

defmodule AshPromotion.StaleTest do
  use Promotion.Test.DataCase, async: false

  require Ash.Query

  alias AshPromotion.StaleTest.Manifest
  alias Promotion.Test.Repo

  test "verify stamps prepared_hash from the artifact content hash" do
    slot = Acts.open_slot!(slot_key())
    candidate = verified_candidate(slot, hash: "h1")

    assert candidate.prepared_hash == "h1"
    assert candidate_row(candidate.id).prepared_hash == "h1"
  end

  test "refuses promotion when the release manifest moved, then promotes once unbound" do
    Application.put_env(:ash_promotion, :release_manifest, AshPromotion.StaleTest.Manifest)

    on_exit(fn -> Application.delete_env(:ash_promotion, :release_manifest) end)

    slot = Acts.open_slot!(slot_key())
    candidate = verified_candidate(slot, manifest_digest: "digest-1")
    {:ok, shadowed} = Acts.build_shadow(slot, candidate)
    pass_shadow_run(candidate)
    Proposals.set(candidate.proposal["id"], :passed, :approved)

    Manifest.set("digest-2")
    assert {:error, {:stale, :manifest_changed}} = Acts.promote(shadowed, candidate)

    Application.delete_env(:ash_promotion, :release_manifest)

    assert {:ok, promoted} = Acts.promote(shadowed, candidate)
    assert promoted.epoch == 1
    assert promoted.current_candidate_id == candidate.id
    assert candidate_row(candidate.id).status == :active
  end

  test "refuses promotion on a journal digest that no longer recomputes, then promotes with the recomputed digest" do
    slot = Acts.open_slot!(slot_key())
    candidate = verified_candidate(slot)

    seed_rows(slot, candidate, 2)
    rows = seam_rows(slot.id)
    {:ok, shadowed} = Acts.build_shadow(slot, candidate)
    Proposals.set(candidate.proposal["id"], :passed, :approved)

    run = shadow_run_for(candidate.id)

    assert run.journal == %{
             "from_epoch" => 0,
             "from_seq" => 1,
             "to_epoch" => 0,
             "to_seq" => 2,
             "n" => 2
           }

    Acts.complete_shadow_run!(run, counts(), :pass, digest: "wrong")

    assert {:error, {:stale, :journal_changed}} = Acts.promote(shadowed, candidate)

    digest = AshPromotion.ShadowRunner.journal_digest(Enum.sort_by(rows, & &1.seq))
    Acts.complete_shadow_run!(run, counts(), :pass, digest: digest)

    assert {:ok, promoted} = Acts.promote(shadowed, candidate)
    assert promoted.epoch == 1
    assert promoted.current_candidate_id == candidate.id
  end

  test "refuses promotion when the artifact changed after verify" do
    slot = Acts.open_slot!(slot_key())
    {slot, _current} = promote_current(slot)

    candidate = verified_candidate(slot, hash: "h1")
    assert candidate.prepared_hash == "h1"

    drifted =
      Repo.update!(
        Ecto.Changeset.change(candidate, artifact: %{candidate.artifact | "content_hash" => "h2"})
      )

    {:ok, shadowed} = Acts.build_shadow(slot, drifted)
    pass_shadow_run(drifted)

    assert {:error, {:stale, :candidate_changed}} = Acts.promote(shadowed, drifted)

    row = candidate_row(candidate.id)
    assert row.prepared_hash == "h1"
    assert row.artifact["content_hash"] == "h2"

    fresh = slot_row(slot.id)
    assert fresh.epoch == 1
    assert fresh.current_candidate_id != candidate.id
    assert fresh.shadow_candidate_id == candidate.id
  end

  defp slot_key, do: "stale.i3.#{System.unique_integer([:positive])}"

  defp verified_candidate(slot, opts \\ []) do
    candidate = Acts.propose!(slot, opts)
    Proposals.set(candidate.proposal["id"], :passed, :approved)
    {:ok, verified} = Acts.verify(candidate)
    verified
  end

  defp promote_current(slot) do
    candidate = verified_candidate(slot)
    {:ok, shadowed} = Acts.build_shadow(slot, candidate)
    pass_shadow_run(candidate)
    {:ok, promoted} = Acts.promote(shadowed, candidate)
    {promoted, candidate}
  end

  # The run SetShadow opened for this candidate; the test completes it with a
  # digest recomputed over the journal range the run declares.
  defp pass_shadow_run(candidate) do
    run = shadow_run_for(candidate.id)
    Acts.complete_shadow_run!(run, counts(), :pass, digest: journal_digest())
  end

  defp shadow_run_for(candidate_id) do
    ShadowRun |> Ash.Query.filter(candidate_id: candidate_id) |> Ash.read_one!(authorize?: false)
  end

  defp seed_rows(slot, candidate, n) do
    for seq <- 1..n do
      Ash.create!(
        SeamRow,
        %{
          slot_id: slot.id,
          epoch: 0,
          seq: seq,
          request_id: Ash.UUID.generate(),
          request: %{"event_type" => "repeat", "seq" => seq},
          result: %{"status" => "answered", "value" => "answer-#{seq}"},
          candidate_id: candidate.id
        },
        action: :record,
        authorize?: false
      )
    end
  end

  defp seam_rows(slot_id) do
    SeamRow |> Ash.Query.filter(slot_id: slot_id) |> Ash.read!(authorize?: false)
  end

  defp counts do
    %{
      n: 0,
      reproduced: 0,
      agree: 0,
      diverge: 0,
      unknown_current: 0,
      unknown_candidate: 0,
      unreproducible: 0,
      errored: 0
    }
  end

  defp journal_digest(rows \\ []), do: AshPromotion.ShadowRunner.journal_digest(rows)

  defp slot_row(slot_id) do
    Slot |> Ash.Query.filter(id: slot_id) |> Ash.read_one!(authorize?: false)
  end

  defp candidate_row(candidate_id) do
    Candidate |> Ash.Query.filter(id: candidate_id) |> Ash.read_one!(authorize?: false)
  end
end
