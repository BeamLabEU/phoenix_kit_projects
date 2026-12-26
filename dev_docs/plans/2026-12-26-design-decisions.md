# Design decisions, 2026-12-26 (PR #73)

Open questions from the PR-review round and the general review, settled with
the external panel (codex, agy, grok, vibe, kimi; one brief for four repos,
each seat in its own copy). Decided on the arguments, not the vote; the
smallest change that settles each, the safer one when close.

## D1. `apply_shift/1` writes no Activity entry — no change

A one-off maintenance task whose every run (moved uuids, cutoff, earlier
forced runs) is already recorded in its setting, inside the transaction. A new
activity action, History sentence and seven translations buy little. All seats
agreed.

## D2. GET /events had no way to leave called-off events out — built (a)

Optional `cancelled=false`, applied before the 200-row cap; absent or `true`
behaves as before, any other value is a 422. Documented in the API docs
source. Changing the default (b) would break clients. All seats agreed.

## D3. RefText.expand in ProjectShowLive untested with a ref — built (a)

LiveView tests for the Done note, a hand-on note and the reopen reason, each
with a `#KEY-N` ref, asserting the stored mention token. All seats agreed.

## D4. Tests register users by hand (~170 sites) — separate follow-up PR

Mechanical churn would hide this PR's real diff; new tests use
`PhoenixKit.Test.Fixtures`. All seats agreed.

## D5. `settle_tree` re-ticked a parent reopened by hand — built (a)

A parent is ticked only when that write changed its subtasks (their uuids or
statuses); the change propagates upward, and the reopening pass still covers
the whole tree. Callers pass the shape from before the write (move, sync,
restore, task conversion) or the touched parent; with neither it falls back
to the old whole-project pass. A stored "reopened by hand" marker (b) would be
a schema change. All seats agreed.

## D6. Idempotency rows never pruned, no request fingerprint — retention built (a), fingerprint escalated

A stored answer is replayed for 72 hours; each idempotent call, holding the
key's lock, deletes that API key's stored rows older than that (pending rows
never), and an expired header runs as new. 72 hours is on the conservative
side of the usual 24 hours. agy, grok and vibe argued for (a) now; codex
wanted the window approved first and kimi called the window a policy choice.
Replaying a cached answer for three days instead of forever is reversible and
narrows the stale-replay problem, so it was built; the window is one constant
(`ApiKeys.retention_hours/0`). The fingerprint (b) — a different request under
a reused key answered 422 `idempotency_key_reused` — needs a new column (kimi's
alternative, the hash inside the stored `body`, mixes internal data into the
replayed answer) and is a client-visible contract change: **escalated**.

## D7. Notifications linked dashboard-only members to admin pages — built (a)

A recipient who cannot reach the admin pages (`Authz.module_reacher?/1`
false) gets `/dashboard/projects?open=<project uuid>` (`Paths.member_project/1`),
which `MemberProjectsLive` already resolves against the member's own
projects. The link opens the project, not the task: opening a task in the
member popup needs ProjectShowLive's embedded mount to take one, left for its
own change. Admin recipients keep the task, comment and notes anchors. All
seats agreed on (a).

## D8. Event form dropped a picked time and saved midnight — built (a)+(b)

A start time picked while All day is ticked makes the event timed; a timed
event with no start, or a time that does not read (`27:00`), is refused with a
message; an explicit 00:00 is accepted. The form has no `phx-change`, so the
rule lives on the server rather than in disabled inputs. An edit action (c) is
a feature for later. All seats agreed.

## D9. Invoiced-entry refs outlive a voided Billing draft — escalated

All seats saw (a) — `Invoicing.release(invoice_uuid)` plus a trigger — as the
shape, and codex, agy and grok all flagged the policy: releasing refs lets the
hours be billed again and unlocks ledger edits, so which invoice states
qualify, who may release, and how Billing calls it on void are decisions with
money attached, and the Billing side is cross-repo. A read-time join on
Billing's table (b) couples the modules; an FK (c) is a schema change.
**Escalated**, nothing built.

## Escalated to Max

- **D6 (b)** request fingerprint for Idempotency-Key: a new column (or hash in
  the stored body) and a new 422 answer for clients reusing a key.
- **D9** releasing invoiced hours when a Billing draft is voided or discarded:
  eligible states, permission, audit, and the Billing hook (cross-repo).
