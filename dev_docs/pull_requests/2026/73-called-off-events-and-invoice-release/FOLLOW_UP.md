# Follow-up: PR #73

Merged onto `main` on 2026-12-26 with #74 and #75. #73 and #74 both extended the event list
`ProjectCalendarLive` reloads on; both additions were kept.

| Finding (`CLAUDE_REVIEW.md`) | Resolution |
|---|---|
| A failed automatic release of a voided invoice is reported as done | Fixed on `main`: `Invoicing.release_voided/1` returns the error, so Billing retries. A test makes the release fail. |
| A default dependency is drawn onto work already begun or done | Fixed in the follow-up PR: not intended. `template_dep_dependents/1` leaves out rows that are `in_progress` or `done`; only `waiting` / `todo` rows gain the edge. Test in `general_review_test.exs`. |
| Comment over the wrong function (`add_via_tab`) | Fixed in the follow-up PR: the side panel's comment is over `side_panel_toggle` again, and the typed list's tick comment, stranded above it since before #73, over `outline_tick`. |
