defmodule AshPromotion.AskTest do
  @moduledoc """
  The ask contract and invariant I9: the current candidate's answer is served
  and journaled with its epoch and artifact; an `unknown` is never coerced —
  it routes through the slot's residual route.
  """

  use Promotion.Test.DataCase, async: false

  require Ash.Query

  describe "answered by the current candidate" do
    test "the result names the epoch, candidate and artifact that served it" do
      answers = %{Jcs.encode(%{"q" => 1}) => "routine"}
      {slot, candidate} = promoted_slot("ask.slot", answers)

      assert {:ok, result} = AshPromotion.ask("ask.slot", %{"q" => 1})

      assert result.status == :answered
      assert result.value == "routine"
      assert result.epoch == 1
      assert result.candidate_id == candidate.id
      assert result.artifact["content_hash"] == candidate.artifact["content_hash"]
      assert is_nil(result.residual)
      assert is_integer(result.latency_us)

      {:ok, [row]} =
        SeamRow
        |> Ash.Query.filter(slot_id == ^slot.id)
        |> Ash.read(authorize?: false)

      assert row.result == %{"status" => "answered", "value" => "routine", "residual" => nil}
      assert row.candidate_id == candidate.id
      assert row.epoch == 1
      assert row.seq == 1
    end
  end

  describe "unknown routing (I9)" do
    test "the residual route's answer is served, and the row keeps the residual reference" do
      {slot, _candidate} = promoted_slot("ask.route", %{"__unknown__" => true})
      Residual.set_mode(:answered, "review")

      assert {:ok, result} = AshPromotion.ask("ask.route", %{"missing" => 2})

      assert result.status == :answered
      assert result.value == "review"
      assert result.residual == {:verdict, result.request_id}

      {:ok, [row]} =
        SeamRow
        |> Ash.Query.filter(slot_id == ^slot.id)
        |> Ash.read(authorize?: false)

      assert row.result["status"] == "answered"
      assert row.result["value"] == "review"
      assert row.result["residual"] != nil
    end

    test "an unanswered route leaves the ask unknown, with the residual reference" do
      {_slot, _candidate} = promoted_slot("ask.route.unknown", %{"__unknown__" => true})
      Residual.set_mode(:unknown)

      assert {:ok, result} = AshPromotion.ask("ask.route.unknown", %{"missing" => 2})

      assert result.status == :unknown
      assert is_nil(result.value)
      assert result.residual == {:verdict, result.request_id}
    end

    test "a refused route refuses the ask; the decoder's unknown is never coerced" do
      {_slot, _candidate} = promoted_slot("ask.route.error", %{"__unknown__" => true})
      Residual.set_mode(:error)

      assert {:ok, result} = AshPromotion.ask("ask.route.error", %{"missing" => 2})

      assert result.status == :refused
      assert result.residual == {:residual_error, :residual_refused}
    end
  end

  test "an unknown slot is refused, never crashed" do
    assert {:error, {:unknown_slot, "no-such-slot"}} = AshPromotion.ask("no-such-slot", %{})
  end

  test "a slot with journal sample 0.0 journals nothing" do
    slot =
      Ash.create!(
        Slot,
        %{
          key: "ask.sample",
          contract: %{},
          residual_route: %{"kind" => :human_verdict, "target" => "test.verdict"},
          journal: %{
            "record" => false,
            "sample" => 0.0,
            "max_rows" => 100,
            "from_epoch" => 0,
            "from_seq" => 1,
            "to_epoch" => 0,
            "to_seq" => 0,
            "n" => 0
          }
        },
        action: :open,
        authorize?: false
      )

    {_slot, _candidate} = promote_first_candidate(slot, %{Jcs.encode(%{"q" => 1}) => "routine"})

    assert {:ok, result} = AshPromotion.ask("ask.sample", %{"q" => 1})
    assert result.status == :answered

    {:ok, rows} =
      SeamRow
      |> Ash.Query.filter(slot_id == ^slot.id)
      |> Ash.read(authorize?: false)

    assert rows == []
  end

  # A slot promoted to one candidate: propose → verify → shadow → a passing
  # replay of the run `build_shadow` opened over the slot's (empty) epoch-0
  # journal window → the person's approval → promote. The slot's journal
  # carries the window bounds, because that journal is the run's evidence key.
  defp promoted_slot(key, answers) do
    slot = Ash.create!(
      Slot,
      %{key: key, contract: %{}, journal: empty_window(), residual_route: test_route()},
      action: :open,
      authorize?: false
    )

    promote_first_candidate(slot, answers)
  end

  defp promote_first_candidate(slot, answers) do
    candidate = Acts.propose!(slot, locator: %{"answers" => answers})
    {:ok, candidate} = Acts.verify(candidate)
    Proposals.set(candidate.proposal["id"], :passed, :approved)
    {:ok, slot} = Acts.build_shadow(slot, candidate)

    {:ok, _run} = AshPromotion.ShadowRunner.replay(shadow_run_for(candidate.id))

    {:ok, slot} = Acts.promote(slot, candidate)
    {slot, candidate}
  end

  defp empty_window do
    %{"from_epoch" => 0, "from_seq" => 1, "to_epoch" => 0, "to_seq" => 0, "n" => 0}
  end

  defp test_route do
    %{"kind" => :human_verdict, "target" => "test.verdict"}
  end

  defp shadow_run_for(candidate_id) do
    ShadowRun |> Ash.Query.filter(candidate_id: candidate_id) |> Ash.read_one!(authorize?: false)
  end
end
