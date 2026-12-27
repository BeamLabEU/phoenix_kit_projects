# PR #77 — Fix the findings from #73's review

**Author:** mdon (one commit by timujinne) · **State when reviewed:** open, head `43a713bf`, merged onto `main`
(`ac3ac132`) in the working tree, not committed
**Reviewer:** Claude (Opus 5.6) · **Date:** 2026-12-27

**Verdict:** good to merge. No bugs found; one line of documentation to bring up to date.

## NITPICK: `AGENTS.md` does not say the new exception

"**TaskDependency** — … auto-applied when both are in the same project" is no longer the whole rule: a row already
`in_progress` or `done` does not come to wait on one added after it. Not changed on `main`, where the old behaviour
still holds until the merge. Suggested text, to go in with it:

> auto-applied when both are in the same project, whichever was added first; a row already `in_progress` or `done`
> never comes to wait on one added after it.

## Checked, sound

- **Event times.** `missing_time/4` covers each combination of all-day, start, end date and end time. A time typed but
  unreadable still reaches `:bad_time` (`TimeInput.fold/1` passes it on as typed). An end time with no end date still
  means the same day, and an all-day range still needs no times. Both messages are translated in all seven locales.
- **Default dependencies.** Only the dependents are filtered; the new row still gets its own prerequisites. A
  `waiting` or `todo` row gains the edge as before.
- **Expired Idempotency-Key answers.** The expiry test comes before the "different request" test, so an old header
  with a new request runs instead of answering 409. The row is set back to pending before the work runs, so a crash
  leaves something the next retry can take over, and a 5xx frees it. It runs under the advisory lock, so two requests
  cannot both take the row. The prune and the read use the same cutoff.
- **Wrapping buttons.** `actions_class` on `<.modal>` is in core 3.13.0, the floor.
- **Moved comments.** Each now stands over its own clause.
- **Gettext.** Over the whole PR the only entries added are the two new messages; the rest is line references.

## Tests

On the merged tree: full suite 3211 tests, 0 failures (the five failures the PR names on the author's box do not show
here); JS 48 passed. `mix precommit` clean.
