defmodule AshPromotion.Candidate do
  @moduledoc """
  One versioned implementation proposed to a slot (a Spark fragment of
  `Ash.Resource` carrying `AshStateMachine`).

  The artifact is named by type + key + version + content hash plus a
  decoder-specific locator. `claim` decides the shadow gate (`:equivalent` |
  `:improves`). `acceptance` is written at `propose` and never edited after
  `verify`. The linked `proposal` carries disposition and check — position is
  not disposition, so this map is only a reference (`resource`, `id`, `digest`).

  Status transitions, bound to the same-named actions: `build_shadow :draft →
  :shadow`, `promote :shadow → :active`, `demote :active → :retired`,
  `rollback :retired → :active`, `purge :retired → :released`,
  `withdraw :draft → :withdrawn`.

  What the fragment does not declare: tenancy, ownership, policies, the
  relationship to the slot (`belongs_to :slot` over the `slot_id` attribute,
  `define_attribute?(false)`) and the `postgres` block — the host supplies them.
  """

  use Spark.Dsl.Fragment,
    of: Ash.Resource,
    extensions: [AshStateMachine]

  actions do
    default_accept []
    defaults [:read]

    create :propose do
      description "Machinery or agent files a candidate (`intent: :propose`). Never edited after verify."

      accept [
        :slot_id,
        :kind,
        :artifact,
        :claim,
        :decoder,
        :decoder_opts,
        :proposal,
        :parent_candidate_id,
        :needs,
        :acceptance,
        :manifest_digest
      ]

      validate AshPromotion.Validations.KnownKind
      change AshPromotion.Changes.NextSequence
    end

    update :verify do
      require_atomic? false

      description """
      Machinery: run `Kind.prepare/2` (no effects) and the proposal's check
      writer. Records `prepared_hash` — what the decoder actually loaded — which
      must equal the artifact's content hash.
      """

      accept []

      change AshPromotion.Changes.Verify
    end

    update :build_shadow do
      require_atomic? false
      description "Machinery: `:draft → :shadow` (driven by the slot's act of the same name)."
      accept []
      change transition_state(:shadow)
    end

    update :promote do
      require_atomic? false
      description "The person's cutover: `:shadow → :active` (driven by the slot's act)."
      accept []
      argument :promoted_by_id, :uuid, allow_nil?: true

      change AshPromotion.Changes.RecordPromotion
      change transition_state(:active)
    end

    update :demote do
      require_atomic? false
      description "Machinery or rollback: `:active → :retired` (driven by the slot's act)."
      accept []
      change transition_state(:retired)
    end

    update :rollback do
      require_atomic? false
      description "The person's demote: `:retired → :active` (driven by the slot's act)."
      accept []
      argument :promoted_by_id, :uuid, allow_nil?: true

      change AshPromotion.Changes.RecordPromotion
      change transition_state(:active)
    end

    update :purge do
      require_atomic? false

      description "Machinery: `:retired → :released` at zero in-flight references (driven by the slot's act)."

      accept []
      change AshPromotion.Changes.RecordRelease
      change transition_state(:released)
    end

    update :withdraw do
      require_atomic? false
      description "Machinery: abandon a draft. A negative draw withdraws its candidate."
      accept []
      change transition_state(:withdrawn)
    end
  end

  state_machine do
    state_attribute :status
    initial_states [:draft]
    default_initial_state :draft

    transitions do
      transition :build_shadow, from: :draft, to: :shadow
      transition :promote, from: :shadow, to: :active
      transition :demote, from: :active, to: :retired
      transition :rollback, from: :retired, to: :active
      transition :purge, from: :retired, to: :released
      transition :withdraw, from: :draft, to: :withdrawn
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :slot_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :sequence, :integer do
      allow_nil? false
      public? true
      description "The candidate's place in its slot's history, from 1."
    end

    attribute :kind, :atom do
      allow_nil? false
      public? true

      description "The kind of implementation: a shipped kind, a registered companion kind, or any atom paired with an explicit decoder."
    end

    attribute :artifact, :map do
      allow_nil? false
      public? true
      description "type + key + version + content_hash + locator (ADR-0100 naming)."
    end

    attribute :claim, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:equivalent, :improves]
      description "Decides the shadow gate."
    end

    attribute :decoder, :atom do
      public? true
      description "The decoder module; default AshPromotion.Kind.for(kind)."
    end

    attribute :decoder_opts, :map do
      public? true
      default %{}
    end

    attribute :proposal, :map do
      allow_nil? false
      public? true
      description "%{resource, id, digest} — the ADR-0079-shaped record this candidate proposes."
    end

    attribute :parent_candidate_id, :uuid do
      public? true
      description "The candidate this one would replace at propose time."
    end

    attribute :manifest_digest, :string do
      public? true
      description "The active release digest at propose, when a release manifest is configured."
    end

    attribute :needs, {:array, :atom} do
      allow_nil? false
      public? true
      default []
      constraints one_of: [:clock, :random, :http, :llm, :fs, :tasks]
      description "The closed vocabulary of outside resources the decoder touches."
    end

    attribute :acceptance, :map do
      public? true

      description """
      The pre-registered gate: equivalent → diverge_max 0 + min_cases; improves →
      held_out verdict + interval + digest, unknown_gain_max, min_cases,
      review_divergence. Without min_cases, an equivalent candidate on a slot that
      has recorded nothing passes with nothing compared.
      """
    end

    attribute :prepared_hash, :string do
      public? true
      description "What `prepare` actually loaded; must equal the artifact's content_hash."
    end

    attribute :promoted_by_id, :uuid do
      public? true
    end

    attribute :promoted_at, :utc_datetime_usec do
      public? true
    end

    attribute :released_at, :utc_datetime_usec do
      public? true
    end
  end

  identities do
    identity :unique_sequence, [:slot_id, :sequence]
  end
end
