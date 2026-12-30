defmodule AshPromotion.Telemetry do
  @moduledoc """
  The package's telemetry events, `[:ash_promotion, ...]`:

    * `[:ask, :start | :stop | :exception]` — metadata `slot_key, epoch, kind,
      candidate_id, request_id`, and on `:stop` `outcome: :answered | :unknown |
      :refused | :errored` and `residual`.
    * `[:shadow, :diff]` — metadata `slot_key, candidate_id, request_id,
      value_changed`.
    * `[:slot, :build_shadow | :promote | :rollback | :purge]` — metadata
      `slot_key, epoch, candidate_id, actor_type`.
    * `[:slot, :purge, :refused]` — metadata `slot_key, references`.
    * `[:reading, :computed]` — metadata `slot_key, reading`.

  Case ids ride spans and seam rows only — never metric labels. A host declares
  the metrics: counter `ash_promotion.ask.count{slot_key,kind,outcome}`,
  distribution `ash_promotion.ask.duration{slot_key,kind}`, gauge
  `ash_promotion.left_shift.ratio{slot_key}`.
  """

  @spec ask_start(AshPromotion.Pointer.t(), String.t()) :: :ok
  def ask_start(pointer, request_id) do
    :telemetry.execute([:ash_promotion, :ask, :start], %{}, %{
      slot_key: pointer.slot_key,
      epoch: pointer.epoch,
      kind: pointer.kind,
      candidate_id: pointer.candidate_id,
      request_id: request_id
    })
  end

  @spec ask_stop(AshPromotion.Pointer.t(), String.t(), AshPromotion.Result.t()) :: :ok
  def ask_stop(pointer, request_id, result) do
    outcome =
      case result.status do
        :answered -> if result.residual, do: :answered, else: :answered
        other -> other
      end

    :telemetry.execute([:ash_promotion, :ask, :stop], %{duration: result.latency_us || 0}, %{
      slot_key: pointer.slot_key,
      epoch: pointer.epoch,
      kind: pointer.kind,
      candidate_id: pointer.candidate_id,
      request_id: request_id,
      outcome: outcome,
      residual: result.residual != nil
    })
  end

  @spec shadow_diff(AshPromotion.Pointer.t(), String.t(), boolean()) :: :ok
  def shadow_diff(pointer, request_id, value_changed) do
    :telemetry.execute([:ash_promotion, :shadow, :diff], %{}, %{
      slot_key: pointer.slot_key,
      candidate_id: pointer.shadow_candidate_id,
      request_id: request_id,
      value_changed: value_changed
    })
  end

  @spec slot_act(atom(), Ash.Resource.record(), String.t() | nil, atom() | nil) :: :ok
  def slot_act(act, slot, candidate_id, actor_type) do
    :telemetry.execute([:ash_promotion, :slot, act], %{}, %{
      slot_key: slot.key,
      epoch: slot.epoch,
      candidate_id: candidate_id,
      actor_type: actor_type
    })
  end

  @spec purge_refused(Ash.Resource.record(), non_neg_integer()) :: :ok
  def purge_refused(slot, references) do
    :telemetry.execute([:ash_promotion, :slot, :purge, :refused], %{}, %{
      slot_key: slot.key,
      references: references
    })
  end

  @spec reading_computed(Ash.Resource.record(), map()) :: :ok
  def reading_computed(slot, reading) do
    :telemetry.execute([:ash_promotion, :reading, :computed], %{}, %{
      slot_key: slot.key,
      reading: reading
    })
  end
end
