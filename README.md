# AshPromotion

One promotion lifecycle for any versioned implementation — rules, model profiles, BEAM code, FPGA
artifacts, event-sourced projections.

A **slot** is a named implementation point that serves one current implementation and changes only by
promotion. A slot holds at most three candidates: one `shadow`, one `current`, one `retired` (the
retired candidate stays warm until purged). Every change to any slot moves through the same recorded
acts, whatever the kind:

```text
 OBSERVE      PROPOSE        VERIFY           SHADOW              CUTOVER            SOFT-PURGE
 reading ─▶ Candidate ─▶ check recorded ─▶ build_shadow ─▶ ShadowRun ─▶ promote (person) ─▶ purge (0 in flight)
            + proposal     passed/errored    replay | live      epoch + 1           never brutal
                                                                  └─▶ rollback (person) while retired is warm
```

The vocabulary is the house's existing convention (`AshEvents.Projections.Promotion`): candidate status
`:draft → :shadow → :active → :retired → :released` (plus `:withdrawn`). A candidate's slot position is a
**service position, not a disposition**: whether a person wants it stays on the linked proposal (an
ADR-0079-shaped record the host owns, read through the `AshPromotion.Proposal` behaviour) and never on the
slot.

## Fragments

The package ships four Ash resource fragments. They declare attributes, actions, transitions, identities
and validations only — never tenancy, policies, data layer or effects; a host instantiates them on its
own base resources:

```elixir
defmodule MyApp.Promotion.Slot do
  use MyApp.Resource,
    fragments: [AshPromotion.Slot],
    domain: MyApp.Promotion

  # tenancy, ownership, audit, policies — the host's, as every ash_* fragment
end
```

| Fragment | What it carries |
|---|---|
| `AshPromotion.Slot` | the named point: `key`, `contract` (+ digest), `residual_route`, `epoch`, the pointer triple (`current` / `shadow` / `retired` candidate ids), `journal`, optional `guard`, last `reading` |
| `AshPromotion.Candidate` | one versioned implementation: `kind`, `artifact` (type + key + version + content hash + locator), `claim`, decoder, linked `proposal`, pre-registered `acceptance`, `needs`, state machine `status` |
| `AshPromotion.ShadowRun` | one replay/live comparison of a candidate against the recorded seam: counts, examples, `gate`, keyed to the candidate hash and contract digest |
| `AshPromotion.SeamRow` | the seam journal: every real ask (epoch, sequence, request, result, latency) with the shadow's answer in its `shadow` lane |

## Kinds

A kind is an adapter implementing `AshPromotion.Kind` (`prepare / evaluate / agree? / activate /
references / release / live_shadow?`). Shipped: `AshPromotion.Kind.Rule` (an `AshRules` bundle,
optional dependency `:ash_rules`), `AshPromotion.Kind.Model` (an `AshJudgments` question_version
with a pinned profile, optional dependency `:ash_judgments` — a shadow evaluation records a
`mode: :shadow` row with `shadow_of`, never banded, never materialised) and `AshPromotion.Kind.Fpga`
(a wire v1 `table_image`, answered by an `AshPromotion.Device` — the double-banked
`AshPromotion.Device.Sim` by default, the same behaviour a board bridge implements; the lowering
`AshPromotion.Fpga.Image.lower/2` refuses anything outside the conjunction subset) and
`AshPromotion.Kind.Beam` (a BEAM module named by md5, prepared in a `:peer` VM the host
builder boots from the artifact's `ref` — `AshPromotion.Kind.Beam.Builder`, `config
:ash_promotion, beam_builder:` — answered from that peer, cut over by `:code.load_binary/3`
with the bytes retained in `AshPromotion.Kind.Beam.Binaries` for a peerless rollback, and
released by `:code.soft_purge/1`, never `:code.purge/1`; a candidate whose module implements
`code_change/3` is refused at prepare — the kind is for stateless function seams) and
`AshPromotion.Kind.Projection` (a host-supplied `ash_events_projections` projector: prepare
loads it and mirrors `Promotion.build_shadow!/1`'s own precondition, `evaluate/3` answers the
family's serving state from `Promotion.serving/2` and its Registry row — a slot carrying this
kind is an operations slot: which projection build serves, not a judgment — and `activate/2`
drives `Promotion.promote/3` (or `rollback/2`) with the slot's current candidate as the live
side, refusal tuples mapped through unchanged; release leaves "retire for real by omission"
to the convention. No mix dependency: upstream the convention is split between the hex
release and the projection fork, so the dep is host-supplied and every dispatch is
load-guarded (`{:error, :ash_events_projections_not_loaded}`); the full delegation proof
(real projectors through promote/rollback) runs where both deps coexist).
A host may ship its own decoder module per candidate (`decoder`
attribute); the default comes from `AshPromotion.Kind.for/1`.

## Dispatch

`AshPromotion.ask(slot_key, request, opts)` answers from the current candidate; every result names its
`epoch` and the artifact digest that produced it, so lineage reconstructs why a value counted without
re-calling anything. An adapter's `:unknown` is never coerced: it routes to the slot's `residual_route`
through `AshPromotion.Residual` (question, human verdict, attention, or none). When a shadow candidate is
set and the adapter serves live shadow, the same packet is evaluated on the shadow **after** the caller's
answer is built, never served, written to the `SeamRow.shadow` lane, and emitted as
`[:ash_promotion, :shadow, :diff]`.

## RTL (W6a)

`rtl/table_engine.sv` is the wire-v1 table engine in RTL: an Avalon-MM slave
that transcribes `AshPromotion.Fpga.Wire`'s image bytes, packet words and
three-valued row evaluation, and mirrors the double-banked device behaviour of
`AshPromotion.Device.Sim` (epoch, generation, per-bank in-flight, dropped,
release refused while in flight). Its register map is the interface the board
bridge (W6b) talks; the module header is the contract. The cocotb testbench
(`rtl/tb/tb_table_engine.py`) replays `test/support/fpga/wire_golden.jsonl` —
the same golden file the Elixir wire tests read — and exercises the bank
semantics; `rtl/tb/image_builder.py` is the byte-level transcription of
`encode_image`/`encode_packet` (asserted against the golden file before any
vector is driven). `make check` lints (Verilator + Icarus) and runs the
testbench, `make replay` runs the golden replay alone, `make formal` runs the
bounded SymbiYosys proofs (`rtl/formal/table_engine.sby`: in-flight never
underflows, a refused release never unloads a bank, the completion trace
never overwrites an unread entry) — reported as `Bounded (depth 64)`, never
claimed as unconstrained proof, and degraded to a notice where sby is absent.
All three run in the `rtl` job of the Lean CI workflow.

## Invariants

Each is a named test in this repository; each refusal is a plain tuple, shaped after
`AshEvents.Projections.Promotion`.

| # | Invariant | Refusal |
|---|---|---|
| I1 | `build_shadow` only from `:draft`, one shadow per slot, only when the linked proposal's check is `:passed` | `{:unexpected_status, name, status}` · `{:check_not_passed, check}` |
| I2 | `promote` only when a `ShadowRun` for this exact candidate hash is `complete` with `gate: :pass` and the proposal disposition is approved | `{:no_shadow_run, _}` · `{:gate, :fail \| :inconclusive}` · `{:not_approved, disposition}` |
| I3 | evidence is keyed to hashes: candidate artifact hash, contract digest, journal digest, manifest digest — any change is stale | `{:stale, :candidate_changed \| :contract_changed \| :manifest_changed}` |
| I4 | the swap is one conditional update per row under the slot's transaction; `epoch` increments; a concurrent promote loses | `{:unexpected_status, _, _}` |
| I5 | `rollback` is the symmetric swap and only while the retired candidate is unreleased | `{:retired_released, id}` |
| I6 | `purge` only a `:retired` candidate and only at zero in-flight references; never a brutal purge | `{:in_flight, n}` |
| I7 | BEAM two-version rule: a second `promote` is refused while a retired candidate is unreleased | `{:old_unreleased, id}` |
| I8 | a shadow evaluation never serves a caller and never applies an effect | — |
| I9 | `unknown` is never coerced: it goes to the slot's residual route | — |
| I10 | only a person (or a governed invocation a person approved) calls `promote`/`rollback`; machinery may propose, verify, shadow, purge | host effect declarations (`human_only` / `approval: :confirm`) |

## Configuration

```elixir
config :ash_promotion,
  # the four host resources (required)
  slot: MyApp.Promotion.Slot,
  candidate: MyApp.Promotion.Candidate,
  shadow_run: MyApp.Promotion.ShadowRun,
  seam_row: MyApp.Promotion.SeamRow,
  # optional behaviours (all host-owned; the package never reads a table itself)
  proposal: MyApp.Promotion.Proposals,      # AshPromotion.Proposal
  residual: MyApp.Promotion.Residual,       # AshPromotion.Residual (default: none)
  release_manifest: MyApp.ReleaseManifest,  # AshAgent.ReleaseManifest-shaped active/2
  device: {MyApp.Device, []},               # AshPromotion.Device (default: Sim)
  reading_cron: "*/5 * * * *",
  purge_cron: "*/10 * * * *"
```

## Pins

Toolchain and dependency pins this package is tested against (CI: `lukegalea/ci-kit`
`elixir-lib.yml@v1`, Elixir 1.20.4 / OTP 27.3.4, Postgres 18):

| Dep | Pin |
|---|---|
| `ash` | `~> 3.42` |
| `spark` | `~> 2.7` |
| `ash_state_machine` | `~> 0.2` |
| `ash_oban` | `~> 0.10` |
| `jason` | `~> 1.4` |
| `jcs` | `~> 0.2` |

A host pins this package to a merged commit whose upstream CI is green — never to a local ref.

## Gates

Package CI on GitHub Actions is the gate of record. The pre-push hook (`bin/install-hooks`) runs the
same static list (`scripts/pre-ci --only push`); tests run in CI on Postgres.
