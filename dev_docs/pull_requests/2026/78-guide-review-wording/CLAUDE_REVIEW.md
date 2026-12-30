# PR #78 — Fix guide review findings: wording and the system checks host contract

**Author:** mdon · **State when reviewed:** open, head `402aed30`, based on `main` (`eb608736`, 0.39.0)
**Reviewer:** Claude (Opus 5.6) · **Date:** 2026-12-30

**Verdict:** good to merge. No bugs found. One gap in the renaming, fixed on `main`; two small texts to change with the
merge; two choices put on record.

## IMPROVEMENT - MEDIUM: the API still says "restore" of an archived project — fixed on `main`

PRJ-1 renames the page's refusals to "Unarchive", the menu item's word, but the API's 403 `project_archived` still said
"read-only until a person restores it" (`web/api/json.ex`), and the generated contract "until a person has restored it"
(`web/api/docs.ex`). An agent passes that on to a person, who then looks for a Restore that is not in the menu: the same
finding by another way. Both say "unarchives" / "unarchived" now, and `api_test.exs` pins them. The PR touches neither
file, so there is no conflict. ("until a person restores it" further down in `docs.ex` is about a held task, whose
button does read Restore.)

## NITPICK: the German hint reads as a countdown — to go in with the merge

The held Done's hint is static by design. Six of the locales say "6 seconds to undo"; German says "**Noch** 6 Sekunden
zum Rückgängigmachen", *6 seconds left*, which is untrue from the second second on. Suggested, both plural forms:

> %{count} Sekunde zum Rückgängigmachen / %{count} Sekunden zum Rückgängigmachen

## NITPICK: `AGENTS.md` keeps the menu item's old name — to go in with the merge

The "Add to project…" entry of "The events slice" still lists "Time on the project". With the PR it is "Log time on the
project". Not changed on `main`, where the old name still holds.

## On record, not changed

- **The hint gives the whole window, not what is left.** A page opened, or My Projects loaded, four seconds into a hold
  also says "6 seconds to undo", and so does a Done being written. The PR says it is a static hint. Telling the time
  left would need the due time out of `QuickDone.held_for/1`; an Undo that comes too late already says so
  (`HeldDone.too_late_text/2`), so nothing is lost.
- **The "May not be needed" note is on every task form without the strict order**, and that order is off by default:
  most sites will see the line on every task. That is what PRJ-5 asked for. If it proves to be noise, showing it only
  to those who may switch the order on (`:edit_settings`) is the smaller form.
- **`CHANGELOG.md`'s 0.39.0 entry** still sends host developers to `AGENTS.md`. It belongs to the release commit, as the
  PR says.

## Checked, sound

- **The moved contract.** All four steps and the example are in the `CheckCatalog` moduledoc, word for word where it
  matters: the 3 s batch, the pool connection held under an `Idempotency-Key`, the hint code's format and its 64
  characters, the tick that stands while the host is not heard. The new sentence, that Settings → Checks appears once a
  check is declared, matches `CheckCatalog.declared?/0` as the settings page and its tab ask it. The example is indented
  enough to stay a code block inside the list.
- **`QuickDone.window_ms/0`** reads the same setting as the timer; the hint rounds up and never says 0.
- **The note and the checkbox** are exact opposites (`@order?`, with the same `@kind`), so one of them is always there.
  `Order.enabled?/1` counts a flag set on a project above, and so does the note.
- **No old wording left** in `lib/` or the tests but the above.
- **Gettext.** Compared entry by entry with `main`: six msgids added, four removed, nothing else changed in any of the
  seven locales; no fuzzy, no empty, all plural forms filled in. "Unarchive" and "May not be needed" are quoted in each
  language with the words of its own menu item and checkbox. `mix gettext.extract --check-up-to-date` passes.
- **`mix.lock`**: mint 1.12.1 → 1.12.2 and nothing else.

## Tests

On the PR's head, against PostgreSQL in a scratch database: 4758 tests, 0 failures, nothing excluded (the five failures
the PR names on the author's box do not show here); JS 173 passed; `mix precommit` clean, `hex.audit` included.

On `main` with the API wording fix: 4758 tests, 0 failures; `mix quality.ci` clean. `mix precommit` stops there at
`hex.audit` on mint 1.12.1 (EEF-CVE-2026-155482) until this PR's lock is merged.
