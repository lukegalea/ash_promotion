defmodule AshPromotion do
  @moduledoc """
  One promotion lifecycle for any versioned implementation.

  A **slot** is a named implementation point that serves one current implementation
  and changes only by promotion. A slot holds at most three candidates — one
  `shadow`, one `current`, one `retired` (the retired candidate stays warm until
  purged). Every change moves through the same recorded acts, whatever the kind:
  observe → propose → verify → shadow → cutover (`promote`, a person's act,
  epoch + 1) → soft-purge (`purge`, zero in flight), with symmetric `rollback`
  while the retired candidate is unreleased.

  The vocabulary is `AshEvents.Projections.Promotion`'s: candidate status
  `:draft → :shadow → :active → :retired → :released` (plus `:withdrawn`). A
  candidate's slot position is a service position, not a disposition: whether a
  person wants it stays on the linked proposal, read through the
  `AshPromotion.Proposal` behaviour.

  Hosts instantiate the four fragments (`AshPromotion.Slot`, `AshPromotion.Candidate`,
  `AshPromotion.ShadowRun`, `AshPromotion.SeamRow`) on their own base resources and
  list them in `config :ash_promotion`. Kinds differ only in an adapter — see
  `AshPromotion.Kind`.

  See the README for the invariant table (I1–I10) and the configuration keys.
  """

  @doc """
  Answers a request from the slot's current candidate.

  Reads the pointer triple from `AshPromotion.Pointer` (refreshed after every
  act, falling back to the slot row), builds one `AshPromotion.Packet`, calls the
  candidate's decoder, and routes the outcome:

    * `{:ok, value}` → `%AshPromotion.Result{status: :answered, value: value}`
    * `:unknown` → the slot's residual route through `AshPromotion.Residual`
    * `{:error, reason}` → `%AshPromotion.Result{status: :refused}`

  When a shadow candidate is set and the decoder's `live_shadow?/0` is true, the
  same packet is evaluated on the shadow **after** the caller's answer is built:
  never served, written to the `SeamRow.shadow` lane, and emitted as
  `[:ash_promotion, :shadow, :diff]`.

  ## Options

    * `:actor` — the actor for the `SeamRow :record` write.
    * `:record?` — override the slot's `journal.record` (default: the slot's).
    * `:shadow?` — force a shadow evaluation for this ask (default: only when a
      shadow candidate is set).
  """
  @spec ask(String.t() | atom(), map(), keyword()) ::
          {:ok, AshPromotion.Result.t()} | {:error, term()}
  def ask(slot_key, request, opts \\ []) do
    AshPromotion.Ask.ask(slot_key, request, opts)
  end
end
