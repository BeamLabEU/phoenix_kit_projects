# Follow-up: PR #78

Merged onto `main` on 2026-12-30.

| Finding (`CLAUDE_REVIEW.md`) | Resolution |
|---|---|
| The API still says "restore" of an archived project | Fixed on `main` before the merge (`3f7757c2`). |
| The German hint reads as a countdown | Fixed after the merge: "Noch" dropped from both plural forms (this commit). |
| `AGENTS.md` keeps the menu item's old name | Fixed after the merge (this commit). |
| The new hint paragraph's bare DOM id in the embeddable form | Fixed after the merge (this commit): namespaced with `@dom`, test updated (`VIBE_REVIEW.md`). |
| `unarchive_project/1`'s `@doc` still said "Restores" | Fixed after the merge (this commit): says "Unarchives" (`VIBE_REVIEW.md`). |
| `CHANGELOG.md`'s 0.39.0 entry names `AGENTS.md` for the host contract | Open: goes into the next release commit. |
| The hint gives the whole window; the "May not be needed" note is on every task form without the strict order | Left as the PR has them. |
