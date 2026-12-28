# Release review: 0.39.0 (Mistral Vibe, second review, 2026-12-28)

Scope: the prepared working tree over `main` at `6cc15c2a` — the 0.39.0 release
prep (version bump, the core floor raised to **3.14.1**, CHANGELOG / README /
AGENTS.md, the gettext refresh) plus the first reviewer's uncommitted fixes.
The first review is `CLAUDE_REVIEW.md` beside this file; this one re-reads
every fix in context rather than re-reviewing the committed PRs #73–#77.

Read in five slices: release prep, order/gate/checks/handoffs/projects, the
API, the pages, the tests and catalogs. **No code changes were needed**:
every fix held up under a second read, and the gate is green (below).

## Verified in context (first review's fixes)

1. **The chain across a row that goes** (`Order.beyond/3`, `chain/3`,
   `bridge_dependencies/2`, `clone_dependencies_in_tx`). Written edges are
   cloned first; each read-through edge is cycle-checked against a graph that
   already sees the earlier inserts (same transaction), so a circle is caught
   when its last edge is attempted. The delete path re-wires through
   `Order.beyond/3` with the gone rows as `chain.out`, done ones excluded.
2. **A parent waiting on its own part** — `Order.task_blockers`' closing set
   and `Handoffs.clear?/4`'s `path` carry the same semantics in both readers;
   `order_circle_test.exs` asks it "however it is asked" (Gate and Handoffs).
3. **An archived block is not entered** (`Handoffs.open_block/3` +
   `archived?/1`); tested in `turn_goes_on_test.exs`.
4. **A begun row never comes to wait on a row added by the same call**
   (`begun_edges/2`). Direction verified through
   `insert_closure_dependency` → `add_dependency(dependent, prerequisite)`:
   the guard skips exactly "existing `in_progress`/`done` dependent, newly
   added prerequisite"; tested in `closure_pull_test.exs`.
5. **A condition deleted by somebody else stays deleted**
   (`Checks.without_deleted/3`, applied in both `unchanged?/3` and
   `replace/3`, before `normalize/2` so a system condition is not judged as
   new).
6. **Conditions locked in one order** (`Checks.lock_rows/1`, `FOR UPDATE` by
   uuid) runs inside `write_form`'s transaction; `SystemChecks.capture/4`
   locks by the same uuid order, so a save and a question cannot wait for
   each other.
7. **The API's 409 `refused` names only what the key may read**
   (`Json.mask_refusals/2`): `tasks:read` per project (`ApiKeys.allows?/3`)
   plus reach into a sub-project for its row (`within_reach?/2`) — stricter
   than the old reach-only check. `refusal_reasons/1` strips `hidden`, the
   `docs.ex` text matches the wire shape, and `api_refused_test.exs` has the
   twins (named where allowed, `{kind, project_uuid}` only where not).
8. **A library pick goes with its conditions** when the form switches to
   "Create new" (`AssignmentFormLive`); tested in
   `system_checks_form_test.exs`.
9. **The task window closes when its project is deleted**
   (`AssignmentViewLive` on `:project_deleted`): the broadcast carries `uuid`
   and fires for every project of the removed subtree; tested.
10. **"Insert a block" DOM ids are namespaced** (`InsertBlock.window`'s `id`
    attr; `ProjectShowLive` passes `insert_window_id/1` — the routed page
    keeps the plain id, an embed carries its project uuid, mirroring
    `insert_button_id/1`).
11. **My Projects reads the list once** (`MemberProjectsLive` reads
    memberships in `handle_params/3`): the LV is not in `@embeddable_lvs`, so
    exporting `handle_params/3` is safe here.
12. **The Timeline judges edit rights on the project structs**
    (`editable_projects/3`: `Projects.get_projects/1`, batched
    `Authz.effective_roles/2`, `can_with_role?/4` in memory; the admin path
    rides `admin_override?` with a nil role). Tested against a block's own
    `authz` floor vs the default.
13. **The dialogs say what confirming gives a person** (`reach_tag/2` with
    `admits`: `:joins` / `:by_task` / `:never`). The two new msgids are in the
    `.pot` and translated in all seven locales; no `fuzzy` anywhere.
14. **The sub-project "next up" Confirm is judged in the project above**
    (the new `may_run?/4` clause asks `Authz.can?/4` of `next_up.project_uuid`
    with the link row; the write re-checks each row's own right). Tested both
    with `assignee_access` and with a managers floor.
15. **The dialog keeps what was typed on a refused write** (`keep_next_up/4`
    on binary error messages and on `additions_refused?`, replacing the flash
    under the open dialog).
16. **`WorkAmount` rounds days on `add`/`less`** (18.4 − 10.4 reads as one
    working day; tested).
17. **The floor bump to 3.14.1 is consistent everywhere**: `mix.exs`
    (`>= 3.14.1 and < 4.0.0`), `mix.lock` (phoenix_kit 3.13.0 → **3.14.1**,
    leaf → 0.17.2, mdex → 0.16.0, mdex_native → 0.5.0, mdex_core new),
    `core_pin_conformance_test.exs` (admits 3.14.1+, rejects 3.13.x and
    3.14.0), CHANGELOG, README, AGENTS.md, `Web.CSP` and
    `DescriptionEditor` comments. The CHANGELOG's "was `>= 3.12.0`" is
    correct release-to-release: 0.38.0 shipped 3.12.0 and the 3.13.0 bump
    (`4a4a7a35`) was never released. Its "`children/0` returns four children
    (it had none)" and "chain moves from V30 to V33" were checked against
    `v0.38.0` (no `def children`, `@current_version 30`).
18. **The gettext refresh is exactly what it should be**: the `.pot` diff is
    1482 reference-line updates plus the two new msgids; every locale filled;
    zero fuzzy entries in all seven `.po` files.
19. **The first review's "left as is" items still hold**: `phoenix_kit_comments`
    is still 0.10.0 in the lock (no `text_transform` hook yet), and
    `change_next_up_picker` still answers a refused addition with a flash.
20. The `SystemChecks` moduledoc's new "overtaken question" sentence describes
    real behavior: `Checks.current?/2` drops an answer whose condition was
    taken by a newer question (`system_asked_at` compared against the
    question's `asked_at`) and judges the move by the tick as saved.

## Notes for the maintainer (no action taken)

- **NITPICK** — `Json.mask_refusals/2` reads `&1.child_project_uuid` and
  matches the key in its clause, so a malformed `:order` reason would crash
  (500, leaking nothing) rather than be masked; the page-side
  `Projects.mask_refusals/2` uses subset patterns and tolerates missing keys.
  All producers (`Gate.order_reasons/2`) build the full shape and would raise
  earlier anyway, and the type declares the key required — fail-closed either
  way. Left as the deliberate typed shape.
- **NITPICK** — `confirm_subproject_next_up/3` keeps the outer socket on a
  refused write (`_socket` discarded) while the `:complete` handler threads
  the returned socket through `keep_next_up/4`. Nothing is committed on
  error, so the outer socket is valid; a consistency nitpick only.
- **NITPICK** — `Handoffs.open_block/3`'s new `archived?/1` is one extra read
  per block entered. Write path only (after a Done), bounded by the blocks
  entered at once; batch only if it ever shows up hot.
- **IMPROVEMENT - LOW** — on `{:error, socket, :stale}` the `:subproject`
  confirm falls to `maybe_sync_and_reload/1`: the dialog closes and what was
  typed is lost, while the `:complete` handler keeps it
  (`next_up_overtaken/4`). A UX decision, left to the maintainer.
- Not checked: anything in a real browser (as in the first review) — the
  progress-slider item there still needs one.

## Checks

| Check | Result |
|---|---|
| Full test suite, database tests included, single partition | 4758 tests, 0 failures (1124 s on a heavily shared machine) |
| JS tests (`node --test test/js/*.test.cjs`) | 173 passed, 0 failed |
| `mix precommit` (format, compile --force --warnings-as-errors, deps.unlock --check-unused, hex.audit, credo --strict, dialyzer) | clean, exit 0; format changed no file; dialyzer's 8 skips are the ignore file's, 0 unnecessary |
| `mix hex.audit` (inside precommit) | no retired packages or advisories |

The suite ran against the locked minimum (phoenix_kit 3.14.1 exactly), which
is also the proof that nothing in the prepared tree calls core above the new
floor. One more test than the first review's 4757 — theirs notes one added
after their run.
