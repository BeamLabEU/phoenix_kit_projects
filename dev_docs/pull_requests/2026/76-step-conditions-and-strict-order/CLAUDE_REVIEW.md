# PR #76 — Add step conditions, blocks from templates, a strict order and access by task

**Author:** timujinne · **State when reviewed:** open, head `dedc43fb`. Reviewed in the authors' joined branch
`994d42b9` (#76 + #73, schema step renumbered to V33), merged onto `main` (`8174a67`) in a scratch tree
**Reviewer:** Claude (Opus 5.6), in four parallel slices (conditions and schema; the plan's writes; rights and API;
pages and figures), each main claim then checked against the code · **Date:** 2026-12-26

**Verdict:** sound for its size, nothing critical, no privilege escalation found. Findings 1–4 should be settled
before a release: 1 and 2 are wrong results under the new switches, 3 and 4 also show with **every switch off**.
All findings are from reading the code; none was reproduced at runtime. Line numbers are the joined tree's.

## 1. BUG - MEDIUM: moving a block out of the plan breaks the strict-order chain

`Projects.detach_subproject/1` (`projects.ex:4857`) and `move_project/2` (via `drop_link/1`) delete the block's row
without `bridge_dependencies/2`, which every delete path calls. With A (open) → Block → C, moving Block out leaves C
waiting on nothing while A is open; with `turn_passing` on, `let_go/2` then releases C and tells its people. Deleting
the same block keeps C waiting on A (`delete_keeps_chain_test.exs`).
Fix: bridge in the same transaction, before the row goes; `detach_subproject/1` needs a transaction for it.

## 2. BUG - MEDIUM: a stale library-task form overwrites newer default conditions

`Task.validate_checks/2` compares the posted list with `changeset.data.checks`, the row as the form was **opened**, and
`Projects.update_task/3` neither locks nor re-reads. If somebody with the settings right adds a system condition
meanwhile, a user without that right saves their older list over it: the rule "only the settings right removes a
system condition" passes, because their copy never had one. The assignment form gets this right (`Checks.replace/3`).
Fix: when `checks` changes, re-read the row `FOR NO KEY UPDATE` and answer the existing `:changed` error if it differs.

## 3. BUG - MEDIUM: archiving a project stops corrections of other people's hours (all switches off)

`:edit_tasks` is now false on an archived project, admins included. `ProjectHoursLive` uses that action as "may change
somebody else's entry" (`:471` and `may_amend?/2`, `:1266`), so nobody can fix a colleague's entry there any more, while
the comment over `@work_actions` says time stays available and the API still allows it (`:log_time`).
Fix: ask those two questions of `%{project | archived_at: nil}`, or say in the comment that the books close.

## 4. IMPROVEMENT - HIGH: rights are read per action and per block on every reload

`ProjectShowLive.load_rights/1` → `granted/3` calls `Authz.can?/3` for 8 actions on the page, 8 on each open block and 1
on each folded one; for a viewer without `admin_all` each call resolves the role from the database again. It runs in
the `load_assignments` pipeline: under `assignee_access`, and with every switch off as soon as the page or one of its
sub-projects is archived. This is the per-item read `AGENTS.md` forbids on a hot path; the existing count test does not
look at the members, grants or roles tables.
Fix: `Authz.effective_roles/2` once for page and blocks, then the floors in memory; a `QueryCounter` test as a member.

## 5. BUG - MEDIUM: a block's own `turn_passing` is not honoured when the project starts

`Handoffs.release_first/1` stops at `passes?(top)`. A first block with the switch on only for itself is never entered,
though a later one is (`open_block/3` asks the block). Its first steps stay `waiting`.

## 6. BUG - MEDIUM: `with_held/3` can tick a parent somebody reopened by hand

`Outline.with_held/3` adds to `touched` every open, all-done parent the gate refuses now, on the grounds that nobody
reopened it. Under the strict order somebody can have: P waits on Q, Q reopens, P is reopened by hand, Q closes through
a move, and P closes with it. That is what #73's rule was made to prevent, and `settle/3` leaves P open.

## 7. BUG - MEDIUM: an open task window does not hear its project being archived

`AssignmentViewLive.@reload_events` lacks `:project_archived` / `:project_unarchived`, and archiving broadcasts only
those. The window keeps its Edit and status controls, and ticking a condition then does nothing without a word.

## 8. IMPROVEMENT - MEDIUM: dialyzer fails, so `mix precommit` is red once this is merged

18 new warnings in the joined branch. Harmless at runtime: 16 are `MapSet` opaqueness (`gate.ex:281`, `order.ex:269`–`347`,
`projects.ex:6619`–`6624`, `project_show_live.ex:5093`), two are specs narrower than their callers
(`project_show_live.ex:2112`, and `:5201`, which passes `Projects.open_projects/2` a map without `uuid` and `label`).
Widen the two specs; settle the `MapSet` ones in the code or in `.dialyzer_ignore.exs`.

## Smaller

- **IMPROVEMENT - MEDIUM:** `SystemChecks.root_map/1` walks `Projects.parent_chain/1` per project (one read per level each);
  `Projects.lines/1` does it in one read per level for all.
- **IMPROVEMENT - MEDIUM:** `POST /tasks/{id}/notes` asks `:edit_tasks`, so an agent's closing note is a 403 on an archived
  project, while time is accepted. Decide which is meant.
- **NITPICK:** `AGENTS.md` says `can_role?/3` does not ask the archive rule; it does. API callers get "a manager key may
  not update_status", which reads as a wrong key: a `project_archived` code would say it.
- **NITPICK:** a Done refused at Confirm drops the typed note (`next_up: nil` is assigned first).
- **NITPICK:** `check_param` with a map as its value raises in the sender's own form (`check_draft.ex:214`, no `is_binary(value)`).
- **NITPICK:** the "embedded" preset pins every new switch except `conditions`; add it or say why not.
- **NITPICK:** sub-project notices now read "Top · Block: line" with every switch off; the description does not list it.

## Checked, sound

The schema step (additive, prefixed, `down` refuses while conditions exist, newest first); every status path reaches
`Gate` under the project lock; releases and notices run after the commit; the host's check functions run outside
transactions, time-limited, and an error is "no answer"; quick Done asks rights, conditions and status again at the write;
access by task ends with the assignment, the account or the switch; the API selects the project before the scope;
no event rendered without a clause; every `<style>` has its nonce; schedule math at zero, weekends and all-skipped.

## Merge order

The authors' proposal is right: **#73 first, then #76** at the joined commit (`994d42b9`), which contains #74 and #75.
#76 as it stands on GitHub conflicts with #73 in 20 files and still calls its schema step V32. If #74 and #75 are wanted
sooner they merge cleanly on their own.

## Tests

Joined branch: full suite 4699 tests, 0 failures; JS 173 passed. None of the findings above has a test today.
Gate: format, compile, unused deps, `hex.audit` and `credo --strict` clean; **dialyzer fails** (finding 8).

Run with `mdex` back at 0.15.4 in `mix.lock`. `main` at `8174a67` had 0.16.0, which brings no Markdown parser, so every
rich-text render raised, with or without this PR; fixed on `main` together with this review. `main` alone: 3054 tests, 0 failures.

---

# Second review, 2026-12-28

**State when reviewed:** open, head `f684e86d`, merged onto `main` (`283bd544`) in a scratch worktree; the merge is
clean. **Scope:** only what changed since the first review (`994d42b9..f684e86d`): each answer to a finding, and the
three merges. The rest of the PR was not read again.
**Reviewer:** Claude (Opus 5.6)

**Verdict:** good to merge. Findings 1–8 are fixed, nothing new above a nitpick.

## The findings, checked in the code

| # | Result |
|---|---|
| 1. Block moved out breaks the chain | Fixed. `detach_subproject/1` and `drop_link/1` call `bridge_dependencies/2` before the row goes, in one transaction. The link lock is taken first and the project row second, the order the other takers keep |
| 2. Stale library-task form | Fixed. `write_task/1` reads `checks` again `FOR NO KEY UPDATE` and compares it with the list the form was opened on. The form shows the `:changed` text; a save that leaves the conditions alone skips the check |
| 3. Hours on an archived project | Fixed. Both questions go through `manages_time?/2`, which asks `:edit_tasks` without the archive's mark; the role floor still holds |
| 4. Rights read per action and block | Fixed. `load_roles/1` reads the page and all its blocks with one `effective_roles/2`, on every reload; events still ask afresh. `project_show_rights_reads_test.exs` counts as a member |
| 5. First block's own `turn_passing` | Fixed for the blocks of the started project (see the limit below) |
| 6. `with_held/3` | Removed; `AGENTS.md` and the `settle_tree/3` doc say that such a parent is closed by a person |
| 7. Task window and the archive | Fixed, archive and restore |
| 8. Dialyzer | Passes. Plain maps and lists replace the `MapSet` seeds with the same results; `load_blocks/2` joins the `no_opaque` list |
| Smaller ones | Fixed as answered: `root_map/1`, notes on an archived project, 403 `project_archived` (only where the restored project would allow the call), the kept Done dialog, `check_param`. Leaving `conditions` out of the "embedded" preset is a stated choice |

## The merges

Each was redone and compared with what was committed (`git show --remerge-diff`). `f9efd21d` did drop this branch's side of
`project_calendar_live.ex` (step controls, the `:if` on the empty state's button); `6db37aa1` puts all of it back.
`bffbb06d` resolved only the place of the side-panel handlers, and `d2719e39` nothing by hand. No other loss found.

## New, none blocking

- **NITPICK:** the "next up" dialog of a sub-project that finished by itself still answers "You may not assign people here."
  with a flash, which sits under the open dialog. The Done dialog now says it inside (`keep_next_up/4`); this one could too.
- **NITPICK (known limit):** on a start, a block that has `turn_passing` only for itself is entered when it is directly in the
  started project, not when it sits inside a block without the switch: `open_block/3` stops at the first block that does
  not pass. Worth a line in the `release_first/1` doc.
- **NITPICK (not this PR's):** "calendar animation sliders coalesce the same way" (`projects_settings_live_test.exs:536`) is
  flaky on a loaded machine: three changes have to land within the 30 ms test flush. The PR does not touch the flush code.

## Tests

On the merged tree, with the committed `mix.lock`: 4740 tests in four partitions, 1 failure, the flaky one above. Its file
failed in 3 of 9 runs beside other heavy jobs and passed 3 of 3 with none of them running. JS: 173 passed. Format, compile
with warnings as errors, unused deps, `hex.audit`, `credo --strict` and dialyzer are clean.
