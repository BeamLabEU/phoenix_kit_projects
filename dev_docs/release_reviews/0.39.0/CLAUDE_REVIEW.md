# Release review: 0.39.0 (Claude, 2026-12-28)

Scope: everything between `v0.38.0` and `main` at `6cc15c2a` (PRs #73–#77),
plus the core floor bump to 3.14.1 that was in the working tree. Read in five
slices: order/gate/conditions, projects and migrations, API and access, the
project page, the other pages. The fixes are in the working tree, not committed.

## Fixed

### BUG - MEDIUM

1. **The API's 409 `refused` named tasks the key may not read.** A blocker in a
   block or project outside the key's grant came with its title.
   `Json.mask_refusals/2` leaves the reason and drops the name.
2. **Deleting or holding a subtask could free a task too early** (strict order).
   The chain was kept through the removed row's own dependencies only, not
   through what its parent waited on or what was under it. Held rows
   (`Order.waits/3`) and deleted ones (`bridge_dependencies/2`) now share
   `Order.beyond/3`. A pair that would close a circle is not written.
3. **A parent waiting on its own part held that part**, so neither could be
   closed (`Order.task_blockers`, `Handoffs.clear?/4`).
4. **The turn entered an archived block**: steps nobody can start were released
   and their people told. `open_block/3` skips it.
5. **Pulling in a library task's prerequisites made a started or done task wait**
   on a row added by the same call, against the rule of PR #77.
6. **A condition deleted by somebody else came back** when a form opened before
   that was saved.
7. **The "next up" dialog after a sub-project finished by itself refused its
   Confirm** to a manager of the project above who is only a worker below. The
   right was asked of the page's project, not of the dialog's. The variant with
   a floor on `update_status` looks older than this release.
8. **A picked library task's conditions stayed on the form** after switching to
   "Create new". Without the settings right a system condition could not be
   taken off, and Save was refused.
9. **The Done and "next up" dialogs said a person would join the project** where
   confirming does not add them (`assignee_access`, or somebody who may not add
   members). Two new texts, translated in all seven languages.

### IMPROVEMENT - MEDIUM

10. Reading through held rows was exponential in a dense chain; each row is now
    read once.
11. The Timeline asked `Authz.can?/3` with a bare uuid per block: the default
    floors instead of the block's own, and reads that grew with the blocks.
12. That "next up" dialog closed on a failed write and lost what was typed.
13. "Insert a block" had fixed DOM ids, so two pages embedded together clashed.
14. Conditions are locked in one order, so two saves cannot deadlock.

### NITPICK

15. A difference of working days could read "8 hours" (`WorkAmount` rounding).
16. A task window stayed open after its project was deleted.
17. My Projects read the project list twice on opening.
18. "You may not assign people here." was a flash under the open dialog.
19. The Leaf version was stale in comments and in `AGENTS.md`.

## Left as is

- **The progress slider may stay at 100** when a condition or the order refuses
  the Done: the server value does not change, so nothing is sent back. Not
  confirmed; it needs a browser.
- `change_next_up_picker` still answers a refused addition with a flash.
- A block archived when its turn came is not entered on restore; a person lets
  its first steps go.
- A block that has `turn_passing` only for itself is entered at the start only
  when it sits directly in the started project.
- Short refs in comments need a `phoenix_kit_comments` release with the
  `text_transform` hook. 0.10.0 does not have it.

## Checks

| Check | Result |
|---|---|
| Full test suite, database tests included, 4 partitions | 4757 tests, 0 failures, none excluded (one more test added after it, run by itself) |
| JS tests | 173 passed |
| `mix format`, `credo --strict`, `dialyzer` | clean (8 dialyzer skips from the ignore file) |
| `mix gettext.extract --check-up-to-date` | up to date; 2191 entries filled in 7 languages, no fuzzy |
| `mix hex.audit` | no retired packages or advisories |
| Compile at the minimum dependency versions | clean, warnings as errors |
| `WITHOUT_STAFF=1` compile (dev) | clean, warnings as errors |

Not checked: anything in a real browser. Items 12, 14 and 17 have no test of their own.
