defmodule AshPromotion.Counters do
  @moduledoc """
  Per-candidate in-flight evaluation counts and per-slot-epoch seam sequences,
  in one ETS table.

  * In-flight counts back invariant I6: `purge` is refused while an evaluation
    is parked inside `Kind.evaluate/3`, and `release/2` of a Beam module maps a
    lingering process to the same refusal.
  * Sequence numbers name a `SeamRow` inside its `(slot, epoch)`. The identity
    `[:slot_id, :epoch, :seq]` is the durable backstop; a caller that loses the
    race retries with the next number from `next_seq/2`. `claim_seq/3` is a
    best-effort floor after learning a peer node's higher sequence — the truth
    is the identity, never the counter.
  """

  @table __MODULE__

  @spec init() :: :ok
  def init do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  end

  @doc "Increments the in-flight count for `candidate_id` and returns the new value."
  @spec enter(String.t()) :: non_neg_integer()
  def enter(candidate_id) do
    init()

    :ets.update_counter(
      @table,
      {:in_flight, candidate_id},
      {2, 1},
      {{:in_flight, candidate_id}, 0}
    )
  end

  @doc "Decrements the in-flight count for `candidate_id` (floor 0)."
  @spec leave(String.t()) :: non_neg_integer()
  def leave(candidate_id) do
    init()

    :ets.update_counter(
      @table,
      {:in_flight, candidate_id},
      {2, -1, 0, 0},
      {{:in_flight, candidate_id}, 0}
    )
  end

  @doc "The in-flight count for `candidate_id`."
  @spec in_flight(String.t()) :: non_neg_integer()
  def in_flight(candidate_id) do
    init()

    case :ets.lookup(@table, {:in_flight, candidate_id}) do
      [{_, n}] -> n
      [] -> 0
    end
  end

  @doc "The next seam sequence for `{slot_id, epoch}`."
  @spec next_seq(String.t(), non_neg_integer()) :: pos_integer()
  def next_seq(slot_id, epoch) do
    init()

    :ets.update_counter(@table, {:seq, slot_id, epoch}, {2, 1}, {{:seq, slot_id, epoch}, 0})
  end

  @doc """
  Raises the local sequence floor to `seq` when a peer node's identity write
  proved it exists. Best-effort: the `[:slot_id, :epoch, :seq]` identity is the
  durable backstop, and a losing writer retries through `next_seq/2`.
  """
  @spec claim_seq(String.t(), non_neg_integer(), pos_integer()) :: :ok
  def claim_seq(slot_id, epoch, seq) do
    init()
    key = {:seq, slot_id, epoch}

    case :ets.lookup(@table, key) do
      [{_, current}] when current >= seq ->
        :ok

      _ ->
        :ets.insert(@table, {key, seq})
        :ok
    end
  end
end
