# Changelog

## Unreleased

The device contract (W2c): the `AshPromotion.Device` behaviour (init /
capabilities / load / evaluate / activate / status / release; result
statuses 0 answered, 1 unknown, 2 refused; `generation` names one boot of
the fabric), the double-banked `AshPromotion.Device.Sim` over the same
bytes, and wire format v1 (`AshPromotion.Fpga.Wire` — image bytes, packet
words, result words; `test/support/fpga/wire_golden.jsonl` is the golden
file the W6a RTL testbench replays). The `Fpga` decoder
(`AshPromotion.Kind.Fpga`): a `table_image` artifact answered through the
configured device (default the Sim), bank from `decoder_opts["bank"]`,
completions from another generation refused `{:stale_generation, gen}`,
references the bank's in-flight count, release refused `{:in_flight, n}`
while a completion is parked. The lowering `AshPromotion.Fpga.Image.lower/2`
transcribes `AshRules.Evaluator.Direct` exactly for `:first_applicable`
bundles and `:deny_overrides` bundles whose rules all assert the same
outcome — applicability and failure conditions as `eq`/`neq` comparators
over ground literals on `missing: :false`/`:no_fact` facts — and refuses
everything else with `{:error, {:unsupported, reason}}`; the property test
holds Sim ≡ Direct over generated bundles with a fixed seed.

The RTL in simulation (W6a): `rtl/table_engine.sv`, an Avalon-MM slave that
transcribes wire v1's image bytes, packet words and three-valued row
evaluation, and mirrors the double-banked `Device.Sim` behaviour (epoch,
generation, per-bank in-flight, dropped, release refused while in flight,
one result per command, a 64-entry completion trace). The cocotb/Verilator
testbench replays `wire_golden.jsonl` (28 vectors, 0 mismatches) and the
device-register scenarios; the python image builder round-trips every golden
image byte-identically and reproduces every golden packet word before any
vector is driven. Bounded SymbiYosys proofs ship in `rtl/formal/`
(in-flight never underflows; a refused release never unloads a bank; the
trace never overwrites an unread entry — mode bmc, depth 64, reported as
`Bounded`, degraded honestly where sby is absent). `make check`, `make
replay` and `make formal` run in the new `rtl` job of the Lean CI workflow.

The `Model` decoder (`AshPromotion.Kind.Model`, optional `ash_judgments`): a
question_version artifact whose pinned profile must report the locator's
digest; the generated `judge_<name>` action serves asks — cache mode `:live`
as current, `:shadow` beside it, `:replay` for a ShadowRun — with `agree?/3`
as `AshJudgments.Cache.diff/2`.

## v0.1.0 (2026-12-30)

Initial release: the slot, candidate, shadow-run and seam-row fragments; the
`Kind` behaviour and the `Rule` decoder; `AshPromotion.ask/3` dispatch with the
pointer, counters, residual routing and telemetry; invariants I1–I10 as named
tests.

