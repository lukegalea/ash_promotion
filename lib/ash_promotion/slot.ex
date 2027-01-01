defmodule AshPromotion.Slot do
  @moduledoc """
  A named implementation point that serves one current implementation and
  changes only by promotion (a Spark fragment of `Ash.Resource`).

  A slot holds at most three candidates — one `shadow`, one `current`, one
  `retired` (the retired candidate stays warm until purged). Its acts, all
  recorded on the slot itself:

    * `:open` — create the slot; stamps the contract digest.
    * `:build_shadow` — machinery; sets the shadow pointer (I1).
    * `:promote` — a person's act (I10): swaps shadow and current in one
      conditional update, `epoch + 1` (I2, I3, I4, I7). Accepts an optional
      `guard` (a person's auto-rollback rule).
    * `:rollback` — a person's act: the symmetric swap (I5).
    * `:purge` — machinery; releases the retired candidate at zero in flight (I6).
    * `:demote_by_guard` — machinery; rollback semantics when the guard breaches.
    * `:record_reading` — machinery; the last computed observe reading.
    * `:sweep_reading` / `:sweep_purge` / `:sweep_trim` — machinery; the
      scheduled sweeps (`AshPromotion.Sweeps.*`) the fragment's `ash_oban`
      triggers run: recompute the reading (a guard breach demotes while the
      retired is unreleased, drift over `drift_max` reopens the proposal),
      retry the purge (refusals are telemetry, never errors), enforce the
      journal cap.

  What the fragment does not declare: tenancy, ownership, policies, timestamps,
  the relationships to the candidates and the `postgres` block — the host
  supplies them, as with every `ash_*` fragment.
  """

  use Spark.Dsl.Fragment,
    of: Ash.Resource,
    extensions: [AshOban]

  oban do
    triggers do
      # The observe sweep: recompute the reading over the recent seam window,
      # act on a guard breach, reopen on drift. Every slot, every five minutes.
      trigger :sweep_reading do
        action(:sweep_reading)
        lock_for_update?(false)
        read_action(:read)
        queue(:ash_promotion_sweeps)
        scheduler_cron("*/5 * * * *")
        worker_module_name(AshPromotion.Slot.AshOban.Worker.SweepReading)
        scheduler_module_name(AshPromotion.Slot.AshOban.Scheduler.SweepReading)
        max_attempts(1)
        actor_persister(:none)
      end

      # The soft-purge sweep: every slot with an unreleased retired candidate
      # gets one more purge attempt. Refusals are telemetry inside the action,
      # never a failed job.
      trigger :sweep_purge do
        action(:sweep_purge)
        lock_for_update?(false)
        read_action(:read)
        where(expr(not is_nil(retired_candidate_id)))
        queue(:ash_promotion_sweeps)
        scheduler_cron("*/10 * * * *")
        worker_module_name(AshPromotion.Slot.AshOban.Worker.SweepPurge)
        scheduler_module_name(AshPromotion.Slot.AshOban.Scheduler.SweepPurge)
        max_attempts(1)
        actor_persister(:none)
      end

      # The journal cap sweep: trim the seam rows down to `journal.max_rows`.
      trigger :sweep_trim do
        action(:sweep_trim)
        lock_for_update?(false)
        read_action(:read)
        queue(:ash_promotion_sweeps)
        scheduler_cron("*/10 * * * *")
        worker_module_name(AshPromotion.Slot.AshOban.Worker.SweepTrim)
        scheduler_module_name(AshPromotion.Slot.AshOban.Scheduler.SweepTrim)
        max_attempts(1)
        actor_persister(:none)
      end
    end
  end

  actions do
    default_accept []
    defaults [:read]

    create :open do
      description "Open a slot. Stamps the contract digest."
      accept [:key, :title, :contract, :residual_route, :journal, :drift_max]

      change AshPromotion.Changes.ContractDigest
    end

    update :build_shadow do
      require_atomic? false

      description """
      Machinery: set the shadow pointer to a `:draft` candidate whose proposal
      check is `:passed` (I1). One shadow per slot.
      """

      accept []
      argument :candidate_id, :uuid, allow_nil?: false

      validate AshPromotion.Validations.ShadowFree
      validate AshPromotion.Validations.CandidateIsDraft
      validate AshPromotion.Validations.CheckPassed

      change AshPromotion.Changes.SetShadow
      change AshPromotion.Changes.TouchSlotPointer
    end

    update :promote do
      require_atomic? false

      description """
      The person's cutover act: swap the shadow candidate to current, the
      current to retired, `epoch + 1`, one conditional update per row (I2, I3,
      I4, I7). A concurrent promote loses.
      """

      accept []
      argument :candidate_id, :uuid, allow_nil?: false
      argument :guard, :map, allow_nil?: true
      argument :promoted_by_id, :uuid, allow_nil?: true

      validate AshPromotion.Validations.ShadowPresent
      validate AshPromotion.Validations.RetiredUnreleased
      validate AshPromotion.Validations.GatePassed
      validate AshPromotion.Validations.Approved
      validate AshPromotion.Validations.EvidenceFresh

      change AshPromotion.Changes.Swap
      change AshPromotion.Changes.EpochGuard
      change AshPromotion.Changes.TouchSlotPointer
    end

    update :rollback do
      require_atomic? false
      description "The person's demote act: the symmetric swap while retired is unreleased (I5)."

      accept []
      argument :promoted_by_id, :uuid, allow_nil?: true

      validate AshPromotion.Validations.RetiredPresent

      change {AshPromotion.Changes.Swap, mode: :rollback}
      change AshPromotion.Changes.EpochGuard
      change AshPromotion.Changes.TouchSlotPointer
    end

    update :purge do
      require_atomic? false

      description "Machinery: release the retired candidate, only at zero in-flight references (I6)."

      accept []

      validate AshPromotion.Validations.RetiredPresent
      validate AshPromotion.Validations.ZeroInFlight

      change AshPromotion.Changes.Purge
      change AshPromotion.Changes.TouchSlotPointer
    end

    update :demote_by_guard do
      require_atomic? false

      description """
      Machinery: rollback semantics when the slot's guard breaches while the
      retired candidate is unreleased. Records `demoted_by: :guard` on the
      reading and keeps `promoted_by_id` nil on the demoted side.
      """

      accept []

      validate AshPromotion.Validations.RetiredPresent

      change {AshPromotion.Changes.Swap, mode: :demote_by_guard}
      change AshPromotion.Changes.EpochGuard
      change AshPromotion.Changes.TouchSlotPointer
    end

    update :record_reading do
      description "Machinery: store the last computed observe reading."
      accept [:reading]
    end

    update :sweep_reading do
      require_atomic? false

      description """
      Machinery (the reading sweep, `AshPromotion.Sweeps.Reading`): recompute
      the reading over the recent seam window; a guard breach demotes while
      the retired candidate is unreleased, else only flags the reading; drift
      over `drift_max` reopens the current candidate's proposal.
      """

      accept []

      change {AshPromotion.Changes.Sweep, sweep: :reading}
    end

    update :sweep_purge do
      require_atomic? false

      description """
      Machinery (the purge sweep, `AshPromotion.Sweeps.Purge`): one more
      `:purge` attempt; every refusal is telemetry and a warning, never an
      error.
      """

      accept []

      change {AshPromotion.Changes.Sweep, sweep: :purge}
    end

    update :sweep_trim do
      require_atomic? false

      description """
      Machinery (the trim sweep, `AshPromotion.Sweeps.Trim`): delete the
      oldest seam rows down to the `journal.max_rows` cap.
      """

      accept []

      change {AshPromotion.Changes.Sweep, sweep: :trim}
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :key, :string do
      allow_nil? false
      public? true
    end

    attribute :title, :string do
      public? true
    end

    attribute :contract, :map do
      public? true
      default %{}
    end

    attribute :contract_digest, :string do
      allow_nil? false
      public? true

      description "Canonical-JSON digest of `contract`; evidence under another digest is stale (I3)."
    end

    attribute :residual_route, :map do
      public? true
      default %{"kind" => :none, "target" => nil}
    end

    attribute :epoch, :integer do
      allow_nil? false
      public? true
      default 0
      description "Incremented by promote, rollback and demote_by_guard."
    end

    attribute :current_candidate_id, :uuid do
      public? true
    end

    attribute :shadow_candidate_id, :uuid do
      public? true
    end

    attribute :shadow_run_id, :uuid do
      public? true
      description "The open shadow run for the shadow candidate."
    end

    attribute :retired_candidate_id, :uuid do
      public? true
    end

    attribute :journal, :map do
      public? true
      default %{"record" => true, "sample" => 1.0, "max_rows" => 5000}
    end

    attribute :guard, :map do
      public? true

      description "Optional auto-rollback rule a person sets at promote time: max_unknown_share over a window."
    end

    attribute :reading, :map do
      public? true
      description "The last computed observe reading (AshPromotion.Reading.compute/2)."
    end

    attribute :drift_max, :float do
      public? true

      description """
      The slot's declared drift threshold: when a reading's shadow drift
      exceeds it, the reading sweep reopens the current candidate's proposal
      (`AshPromotion.Reopen.record_drift/2`). `nil` means no reopen. Hosts
      migrate: a new column on the slot table.
      """
    end
  end

  identities do
    identity :unique_key, [:key]
  end
end
