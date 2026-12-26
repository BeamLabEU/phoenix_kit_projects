# Follow-up: PR #73

Merged onto `main` on 2026-12-26 with #74 and #75. #73 and #74 both extended the event list
`ProjectCalendarLive` reloads on; both additions were kept.

| Finding (`CLAUDE_REVIEW.md`) | Resolution |
|---|---|
| A failed automatic release of a voided invoice is reported as done | Fixed on `main`: `Invoicing.release_voided/1` returns the error, so Billing retries. A test makes the release fail. |
| A default dependency is drawn onto work already begun or done | Open, for the author: may be intended. Settle it before #76's `strict_order` is merged. |
| Comment over the wrong function (`add_via_tab`) | Open, cosmetic. |
