defmodule AshPromotion.StageTest do
  @moduledoc """
  The stage ladder as a pure projection over the candidate's own recorded
  status — never a stored state machine of its own.
  """

  use Promotion.Test.DataCase, async: false

  test "a slot with no candidate is at :observed" do
    slot = Acts.open_slot!("stage.observed")
    assert AshPromotion.Stage.of(slot, nil) == :observed
  end

  test "a fresh candidate is :proposed" do
    slot = Acts.open_slot!("stage.proposed")
    candidate = Acts.propose!(slot)

    assert candidate.status == :draft
    assert AshPromotion.Stage.of(slot, candidate) == :proposed
  end

  test "a verified candidate is :verified" do
    slot = Acts.open_slot!("stage.verified")
    candidate = Acts.propose!(slot)
    {:ok, candidate} = Acts.verify(candidate)

    assert candidate.prepared_hash == candidate.artifact["content_hash"]
    assert AshPromotion.Stage.of(slot, candidate) == :verified
  end

  test "the candidate's state machine statuses are the stages" do
    slot = Acts.open_slot!("stage.ladder")
    candidate = Acts.propose!(slot)
    {:ok, candidate} = Acts.verify(candidate)

    candidate = Ash.update!(candidate, %{}, action: :build_shadow, authorize?: false)
    assert candidate.status == :shadow
    assert AshPromotion.Stage.of(slot, candidate) == :shadow

    candidate =
      Ash.update!(candidate, %{promoted_by_id: nil}, action: :promote, authorize?: false)

    assert candidate.status == :active
    assert AshPromotion.Stage.of(slot, candidate) == :active

    candidate = Ash.update!(candidate, %{}, action: :demote, authorize?: false)
    assert candidate.status == :retired
    assert AshPromotion.Stage.of(slot, candidate) == :retired

    candidate = Ash.update!(candidate, %{}, action: :purge, authorize?: false)
    assert candidate.status == :released
    assert AshPromotion.Stage.of(slot, candidate) == :released
  end

  test "a withdrawn draft is :withdrawn" do
    slot = Acts.open_slot!("stage.withdrawn")
    candidate = Acts.propose!(slot)
    candidate = Ash.update!(candidate, %{}, action: :withdraw, authorize?: false)

    assert AshPromotion.Stage.of(slot, candidate) == :withdrawn
  end
end
