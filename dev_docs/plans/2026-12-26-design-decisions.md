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

## D10. Idempotency-Key reused for a different request — built (D6 (b))

Escalated in D6, then delegated back by Max and put to the panel again
(codex, agy, grok, vibe, kimi; one brief for D10 and D11 that showed what
the agent sees: status, body, `Idempotent-Replayed`). All five: build it.

- **Column, not body or key.** V32 `request_hash VARCHAR(64)`, nullable, on
  `phoenix_kit_project_api_idempotency`. Tucking the hash into the stored
  `body` puts internal data into the replayed answer; mixing it into the
  stored key turns a reused key into a NEW request, the double-write the
  header exists to stop.
- **The hash** (`Json.request_hash/1`): core's `PhoenixKit.API.Canonical` over
  method + path, with the body AND the query params (four seats: an
  `?flag=` on an idempotent write would otherwise collide; grok would leave
  the query out, but including it costs a true retry nothing). Nothing is
  excluded: `occurred_at` stays in (two real entries can differ only there);
  a client that recomputes it on a retry gets the 409 and the message says
  to send the first request unchanged.
- **409 `idempotency_key_reused`**, not 422 — core's machine API already
  answers that code and status, and in this contract 422 means "fix the
  shape, do not retry", which would push the agent to mint a new key and
  append again. `details.first_request_at`; no replay header; answered
  before `run_reserved/2`, so it never overwrites the stored answer.
- **Pending rows too** (all five): a dead request's reservation is taken
  over only by the SAME request (A may have committed 30 minutes before
  dying; running B's 45 would record both). A takeover restarts the row's
  72-hour window (codex: an old reservation's answer would be pruned at
  once), and a pending row past the window binds nothing any more (agy,
  grok: pending rows are never pruned, so it would refuse its header for
  ever).
- **Rolling deploy**: migrate before the new code (new code against a
  missing column answers 503 `idempotency_unavailable`, the safe side); an
  old instance still replays on reuse, as today, until it is gone; rows
  without a hash replay as before and age out in 72 hours.
- The docs said "any unique string per attempt" in the 422 for a missing
  header, which contradicts the contract; it now says one key per write,
  the same on every retry.

## D11. Hours on a voided Billing invoice — built (a) + a narrow (c) (D9)

Escalated in D9, delegated back, same panel; the brief described the
project page's "Invoice effort", the Hours "invoiced" badge and lock, and
Billing's Void / Move to trash / Restore. Found while writing it: Billing
already has a durable hook for other modules (`InvoiceEvents`, since 0.17.0:
`:paid | :refunded | :voided`, at-least-once, enqueued in the same
transaction), so the void half needs no Billing change.

- **Which states free the hours.** Void, by a person: all five. A draft in
  Billing's trash: **no** — four seats (codex, agy, grok, kimi): trash is
  reversible and the effort drafts carry no order, so Billing's
  `:order_has_open_invoices` guard never applies; released, re-billed and
  then restored by someone who never saw a warning, the customer is billed
  twice. Restore → Void in Billing is the path, and nobody is stranded.
  vibe wanted a warning only, on the belief that the order guard covers it;
  it does not. An invoice Billing positively has no record of: released by
  a person (agy, grok, vibe, kimi; codex would refuse). Anything Billing
  cannot answer — off, raising, an unexpected shape — refuses (all five).
  Refunded to void: a person, never automatic (all five).
- **Automatic.** Split three ways: none (codex: a void can be a goodwill
  write-off, and the next "Invoice effort" bills every free hour), every
  void (vibe, kimi), or only a never-sent draft (agy, grok). Built the
  middle: Billing's `:voided` releases an effort draft (`metadata.source_type
  == "phoenix_kit_projects"`) whose `sent_at` is nil — a customer never saw
  it, so it cannot be a write-off. A sent invoice's void stays a person's
  call (the button). Void keeps `sent_at` (checked in Billing's
  `status_changeset/2`).
- **Who.** `:edit_settings` on the project, the right that generated the
  draft (all five): Billing's people decide the void, the project owner
  decides whether the hours go back into the pool. The automatic path logs
  no actor and `via: "billing"`.
- **Record.** Delete the refs (the `entry_uuid` PK stays the one-invoice
  rule; a `released_at` would block the re-bill's insert) and write
  `projects.invoice_released` with the entry uuids, minutes, count, reason
  and `via`, in the SAME transaction, under the invoicing lock of the
  project and of any project an entry has since moved to (codex, grok).
  Idempotent: a second click or delivery deletes nothing and logs nothing.
  It is part of History (`projects.invoice_` is a history prefix, so the row
  is permanent), with a sentence for it and for `invoice_generated`.
- **UI.** The project's ⋮ **Invoices** dialog (all five): each invoice its
  hours are on, Billing's word on it, a link to it in Billing, and **Release
  hours** behind an inline confirm on a void or unknown one; a trashed draft
  says "Restore it in Billing, then void it". It shows while any ref names
  the project even with the billing extension switched off (agy, grok,
  codex), so a cleared rate cannot strand hours. The Hours page keeps its
  ref-based badge (no Billing read per row; it clears by itself after a
  release).
- **Not built.** A per-entry release (an invoice is released whole); a link
  from the Hours badge to the dialog; asking for a right in the project an
  entry has moved to (it is locked, not authorised there).
- **Billing follow-up** (cross-repo, not edited): a durable `:trashed` /
  `:restored` event, or better a synchronous refusal to restore an invoice
  whose source module released its hours — then a trashed draft could be
  released from Projects too.

## Escalated to Max

Nothing open from this PR's review. D6 (b) and D9 were decided with the
panel after Max delegated them (D10, D11).
