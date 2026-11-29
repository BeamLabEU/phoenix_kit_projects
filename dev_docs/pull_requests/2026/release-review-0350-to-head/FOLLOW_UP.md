# Release review 0.35.0 → head: follow-up

Not a PR folder. These are the resolutions for `CLAUDE_REVIEW.md` beside it.

Findings 1–22 were fixed in one commit. The items under "Left as they are"
were not fixed, and the review says why for each.

## Tests

- **Next-up dialog**, `project_show_next_up_test.exs`: someone taken off the
  list by hand stays off when the comment keeps being typed.
- **Removed-task notice**, `notification_coverage_test.exs`: the notice stays
  visible to people who can still open its project, and stops being visible
  once they can't.
- **Rich text**, `description_editor_test.exs`: a mention written as a link
  or picture address puts no markup in the attribute.
- **JS replay**, `night_1126.test.cjs`: the replayed `input` event fires on
  a field covered by the form's `phx-change`. A field with its own
  `phx-change` is neither restored nor fired.

## Gate

- **Suite:** the full suite ran on PostgreSQL in a scratch database, with
  nothing excluded. The baseline before the fixes was 3,022 tests and 0
  failures. The result after the fixes is in the commit message.
- **JS tests:** `node --test test/js/*.cjs` gives 43 passing.
- **`mix precommit`:** passes. This covers compile `--warnings-as-errors`,
  format, `credo --strict`, dialyzer and the dependency audit.
- **Staff-less compile:** `WITHOUT_STAFF=1 mix compile --warnings-as-errors`
  ran in a scratch copy, so the lock was left alone.
- **Dependency floors:** a scratch copy pinned to core 3.7.0, ai 0.28.0,
  comments 0.5.0, entities 0.7.0 and gantt 0.5.0 compiles with
  `--warnings-as-errors`. Before finding 1 it failed on comments 0.5.0.

## For the release

- **Gantt floor:** the requirement moves to `phoenix_live_gantt ~> 0.5` for
  the `style_nonce` attr and its `:fit` fix. The CHANGELOG's Requirements
  section should say so when 0.36.0 is cut.
- **Lock:** it already resolves 0.5.0.
