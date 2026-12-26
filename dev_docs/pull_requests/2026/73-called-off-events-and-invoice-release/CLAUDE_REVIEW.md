# PR #73 — Add called-off events, short task refs in comments, a legacy event time shift

**Author:** mdon · **State when reviewed:** open, head `f068287c`, merged onto `main` (`8174a67`) in a scratch tree
**Reviewer:** Claude (Opus 5.6) · **Date:** 2026-12-26

**Verdict:** good to merge. One bug worth fixing first (or right after), one behaviour to decide.
Nothing was changed on the PR's branch; the fix is given below.

## BUG - MEDIUM: a failed automatic release of a voided invoice is reported as done

`Invoicing.release_voided/1` (`invoicing.ex`) throws away what `run_release/3` answers and always returns
`:ok`. `run_release/3` rescues every error into `{:error, :release_failed}`, so
`BillingEvents.handle_invoice_event(:voided, …)` answers `:ok` even when nothing was released.

Billing's contract (`PhoenixKitBilling.InvoiceEventHandler`): `:ok` finishes the job; `{:error, reason}` or a
raise retries it, up to 20 attempts. A deadlock or a dropped connection at that moment therefore ends the job
and leaves the hours "invoiced". They can still be released by hand from the Invoices dialog, which is why this
is not HIGH, but the durable event exists so that nobody has to.

Fix: collect the answers. `:nothing_to_release` is a success (a second delivery), anything else is returned.

```elixir
invoice_uuid
|> projects_billed_on()
|> Enum.map(&run_release(&1, invoice_uuid, meta))
|> Enum.find(:ok, &match?({:error, reason} when reason != :nothing_to_release, &1))
```

The `@spec`s of `release_voided/1` and `handle_invoice_event/2` become `:ok | {:error, term()}`. Every project is
still tried when one fails; the retry finds no refs in those that succeeded.

## IMPROVEMENT - MEDIUM: a default dependency is now drawn onto work already begun or done

`Projects.template_dep_dependents/1` picks every row of the project whose library task waits on the new one,
whatever its status. Add "Prime" to a project where "Paint" is done or in progress, and "Paint" comes to depend
on an open task. Before the PR only the new row gained edges. It matters more with #76: under `strict_order` such
an edge holds the row's next move. Suggested: leave out rows that are `in_progress` or `done`
(`a.status in ["waiting", "todo"]` for the dependents only). Not verified as unintended, so left to the author.

## NITPICK

- `project_show_live.ex`: `handle_event("add_via_tab", …)` was put between the side panel's comment and its
  clause, so "The side panel beside the list…" now stands over the wrong function.

## Checked, sound

- V31 / V32: additive, guarded, `down` symmetrical, `ExpectedSchema` extended.
- Idempotency: the reuse refusal never overwrites the stored answer; pre-V32 rows compare with nothing; the
  project stays part of the stored key; pruning spares pending rows; an expired pending row can be taken over.
- `keeping_an_owner/4`: the owner rows are locked and read again after the wait, so two owners cannot remove each other.
- `Ledger.unless_invoiced/2` takes the lock a draft prices under; log and broadcast stay after the commit.
- `settle_tree/3`: every caller passes `before:` or `touched:`; a change climbs through the parents it closes.
- `Labels.rehome_assignment_labels!/2`, the legacy event shift (locking, `earlier_runs`, strict uuids), the portal's
  screenshot clean-up on every way out, the Files picker's re-asked right.
- The Invoices events are in both the feature map and the permission map; closing is not gated.

## Tests

Full suite 3153 tests, 0 failures (the idempotency tests that fail behind the author's pooler pass here); JS 43 passed.
The fix above, with a test that makes the release fail, is in `release-voided-errors.patch` beside this file
(`git apply` on this branch); the 15 invoicing tests pass with it.
Gate: format, compile with warnings as errors, unused deps, `hex.audit`, `credo --strict`, dialyzer: clean (with the patch applied).

Run with `mdex` back at 0.15.4 in `mix.lock`. `main` at `8174a67` had 0.16.0, which brings no Markdown parser, so every
rich-text render raised, with or without this PR; fixed on `main` together with this review. `main` alone: 3054 tests, 0 failures.
