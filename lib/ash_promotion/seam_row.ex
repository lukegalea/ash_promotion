defmodule AshPromotion.SeamRow do
  @moduledoc """
  One recorded ask on the seam (a Spark fragment of `Ash.Resource`).

  Every real ask — epoch, sequence, request, result, latency — with the shadow's
  answer in its `shadow` lane (invariant I8: a shadow evaluation's value never
  appears in `result`, only here). Case ids live on rows, never on metrics.

  What the fragment does not declare: tenancy, ownership, policies, the
  relationship to the slot, and the `postgres` block — the host supplies them.
  """

  use Spark.Dsl.Fragment, of: Ash.Resource

  require Ash.Query

  actions do
    default_accept []
    defaults [:read]

    create :record do
      primary? true
      description "The ask path journals the row (machinery)."

      accept [
        :slot_id,
        :epoch,
        :seq,
        :request_id,
        :request,
        :result,
        :candidate_id,
        :shadow,
        :latency_us,
        :recorded_at
      ]

      change AshPromotion.Changes.StampRecordedAt
    end

    update :attach_shadow do
      description "The shadow lane of an already-recorded ask (I8: this lane is never served)."
      accept [:shadow]
      require_atomic? false
    end

    destroy :trim do
      description """
      Machinery: the trim sweep (`AshPromotion.Sweeps.Trim`) deletes the
      oldest rows beyond the journal cap with `Ash.bulk_destroy/4` over this
      action.
      """

      accept []
    end

    read :range do
      description "The replay window: rows of one slot between sequence bounds."
      argument :slot_id, :uuid, allow_nil?: false
      argument :from_epoch, :integer, allow_nil?: false
      argument :to_epoch, :integer, allow_nil?: false
      argument :from_seq, :integer, allow_nil?: false
      argument :to_seq, :integer, allow_nil?: false

      prepare fn query, argument ->
        Ash.Query.filter(
          query,
          slot_id == ^argument.arguments.slot_id and epoch >= ^argument.arguments.from_epoch and
            epoch <= ^argument.arguments.to_epoch and seq >= ^argument.arguments.from_seq and
            seq <= ^argument.arguments.to_seq
        )
      end
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :slot_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :epoch, :integer do
      allow_nil? false
      public? true
    end

    attribute :seq, :integer do
      allow_nil? false
      public? true
      description "The ask's place in its (slot, epoch), from 1."
    end

    attribute :request_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :request, :map do
      allow_nil? false
      public? true
    end

    attribute :result, :map do
      allow_nil? false
      public? true
      description "%{status, value} — what the caller was served."
    end

    attribute :candidate_id, :uuid do
      allow_nil? false
      public? true
      description "The candidate that served the caller."
    end

    attribute :shadow, :map do
      public? true
      description "%{candidate_id, result, diff} — the shadow's lane; never served (I8)."
    end

    attribute :latency_us, :integer do
      public? true
    end

    attribute :recorded_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_position, [:slot_id, :epoch, :seq]
  end
end
