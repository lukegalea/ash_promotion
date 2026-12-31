# Changelog

## Unreleased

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

