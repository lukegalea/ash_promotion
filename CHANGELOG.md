# Changelog

## Unreleased

The loop that reopens (W7): three `ash_oban` scheduled sweeps on the Slot fragment — the reading
sweep (`sweep_reading`, `*/5 * * * *`) recomputes the reading over the current epoch's last
`min(journal.max_rows, 1000)` seam rows, demotes by guard on a breach while the retired candidate is
unreleased (only the `reading.guard_breached` flag once it is released) and reopens the current
candidate's proposal through `AshPromotion.Reopen.record_drift/2` when shadow drift exceeds the new
slot attribute `drift_max` (`check: :incomplete, code: "reopened:drift"`, idempotent — hosts migrate);
the purge sweep (`sweep_purge`, `*/10 * * * *`) retries `:purge` for every slot with a retired
candidate, each refusal telemetry plus a warning, never a raised error; the trim sweep
(`sweep_trim`, `*/10 * * * *`) enforces `journal.max_rows` with one `Ash.bulk_destroy/4` over the
SeamRow fragment's new `:trim` action. The crons are hardcoded DSL defaults (the DSL cannot read
config; `Info.reading_cron/0` and `Info.purge_cron/0` are gone) — a host overrides by declaring its
own distinct-name trigger over the same action. `AshPromotion.Explain.from_row/2` answers "why did
this value count" for a seam row as an `ash_provenance`-shaped plain map (steps slot → epoch →
candidate → artifact digest → result → residual; a `:not_recorded` gap when the candidate was
released before the row was recorded).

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

