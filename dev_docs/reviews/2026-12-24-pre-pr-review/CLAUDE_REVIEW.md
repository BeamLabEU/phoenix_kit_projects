# Pre-PR review of the local change set (2026-12-24)

Scope: `git diff upstream/main...main`: called-off events (V31), logging what happened,
the "Add to project" menu, the one-off legacy event time shift, short refs in comment
threads through the comments module's `text_transform`. Reviewed together with the
comments module. Seat: codex (GPT-6.3-Astra); the re-review of the fixes went to kimi (K3.1 Pro). Every
finding checked in the code.

## Accepted and fixed

| Finding | Commit |
|---|---|
| `--except "A B"` (two uuids in one quoted value) became one exception matching nothing, so both events moved. Values are now split on spaces and commas too, and a non-uuid is refused. | `1dbc9adf` |
| A forced dry run listed events the recorded run had spared, which the forced apply then left alone. The preview now spares the same rows. | `1dbc9adf` |
| Re-review: the forced preview did not apply the forced run's cutoff check, so `--force --before <later>` listed moves the apply refuses. It now refuses the same way. | `cf383771` |
| The events moduledoc said there is no notification fan-out (every write notifies the members); the cancel test claimed "logs it" without checking; the sub-project-hidden test refuted a label the page no longer uses. | `8b7744ff` |
| AGENTS.md: with an older comments module a typed `#ACME-42` stays plain text. | `bfc3fc22` |

## Rejected, with the reason

- *Saving an unchanged comment refreshes a renamed project's label in its token.* The token's uuid is unchanged; the label becomes the current name.
- *Two viewers calling off the same event at once log twice.* Harmless duplicate entry.
- *The log-time form opens for a viewer who may not log time; templates have no menu.* Both predate this change set; saving is refused on the server.
- *A ref inside a code span that also holds a token is expanded; the Events tab keeps old rights after a feature switch until remount.* Rare, cosmetic.

## For Max

- **Published comments + core crash with attachments on.** This repo's lock resolves core 3.13.0 and comments 0.9.0; comments 0.9.0 (and 0.10.0) mount core's `AudioRecorder` without the assigns core 3.13.0 reads, so a composer with attachments raises. The local comments sibling has the fix; it needs a comments release.
- `idempotency_liveness_test.exs` fails 2 of 3 on this box with and without these commits (not part of this change set).

## Tests and gate

Affected files (legacy shift, events slice, feature enforcement): 46 tests, 0 failures, and the legacy shift file again after `cf383771` (5 tests, 0 failures). `mix precommit` on the Hex lock: passed (after `cfb05fa8`, a credo alias in the new test helper).
