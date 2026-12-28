# Follow-up to the 0.39.0 release reviews (2026-12-28)

`CLAUDE_REVIEW.md`: every finding under "Fixed" is fixed in this release; the
items under "Left as is" stay open.

`MISTRAL_REVIEW.md` found no bug. Its four notes:

| Note | Resolution |
|---|---|
| The `:subproject` confirm loses what was typed on `:stale` | Cannot happen: that mode never answers `:stale`. Its steps answer a message or skip the row. The fallback branch that suggested it is removed, so every refused write keeps the dialog. |
| `confirm_subproject_next_up/3` discards the returned socket | Fixed with the above; it threads the socket like the `:complete` handler. |
| `Json.mask_refusals/2` requires `child_project_uuid` | Left. The type declares the key, every producer sets it, and a miss fails closed. |
| One extra read per block entered (`archived?/1`) | Left. Write path only, bounded by the blocks entered at once. |
