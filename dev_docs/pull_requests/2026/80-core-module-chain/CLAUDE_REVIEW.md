# PR #80 — Read the migration version through core's ModuleChain

**Author:** mdon · **State when reviewed:** open, head `6ed343c6`, against `phoenix_kit` 3.15.0 from Hex
**Reviewer:** Claude (Opus 5.6) · **Date:** 2026-12-31

**Verdict:** good to merge, no bugs found. It removes a real danger: a failed read answered 0, "not installed", and
`mix phoenix_kit.update` answers that with a migration whose rollback drops the tables. Merged with the core floor
raised to `>= 3.15.0`, the first core with `PhoenixKit.Migrations.ModuleChain`.

## IMPROVEMENT - HIGH: the new tests never ran — fixed after the merge

They were tagged `:needs_unreleased_core` and excluded in `test_helper.exs`, right while core was unreleased. The tag and
the exclusion are gone.

## IMPROVEMENT - MEDIUM: the point of the change had no test — fixed after the merge

Nothing asserted that an unreadable database raises. `migrations_version_test.exs` now reads through a repo that answers
`{:error, _}` and expects `ModuleChain.UnreadableError`.

## IMPROVEMENT - MEDIUM: the marker was read by core and still written by hand — fixed after the merge

`up/1` and a partial `down/1` built the `COMMENT ON TABLE` themselves. Both go through
`ModuleChain.version_comment/3` now, so the writer and the reader share one format. The marker's text is unchanged
(`pkp_schema:33`).

## Checked, sound

- Core's callers take a raise: `Migrations.Modules.describe/2` reports the module with an error and no version, and
  `Repair.module_version_state/2` answers `:unknown`; neither writes a migration.
- `unmarked_version: 1` keeps an install built by core's old chain at V1. A partitioned table is found now too.
- The prefix rules are the ones `up/1` and `down/1` already applied (`Helpers.validate_prefix!/1`).

## On record, not changed

The chain's guarded `ADD CONSTRAINT` blocks keep their own SQL instead of `ModuleChain.guarded_constraint/4`. They run on
every install and are covered by `migration_replay_test.exs`; rewriting released steps gains nothing.
