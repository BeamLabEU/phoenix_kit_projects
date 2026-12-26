# PR #75 — Fix the new-task window storing the first task's description in the next one

**Author:** timujinne · **State when reviewed:** open, head `c8d439cd`, merged onto `main` (`8174a67`) in a scratch tree
**Reviewer:** Claude (Opus 5.6) · **Date:** 2026-12-26

**Verdict:** good to merge; no findings beyond the limits the PR already lists.

## Checked, sound

- `editor_seq` goes up on "Add" and on a library pick, and `handle_info({:leaf_changed, …})` ignores a change from an
  editor whose id is no longer the current one, which is the late write that caused the bug.
- The posted `editor_seq` is parsed as an integer, only accepted when higher and below 100000, and only reaches an id.
- The posted `unticked` list is compared with the server's own tree; an unknown value has no effect.
- A saved task's editor id is still its uuid, so the reconnect restore for existing records is unchanged.
- `restoreRich` writes only when nothing was typed since (`sync.value === serverOf(sync)`).

## Tests

Full suite 3068 tests, 0 failures; JS 48 passed. The browser behaviour was not checked again by hand.
Gate: format, compile with warnings as errors, unused deps, `hex.audit`, `credo --strict`, dialyzer: clean.

Run with `mdex` back at 0.15.4 in `mix.lock`. `main` at `8174a67` had 0.16.0, which brings no Markdown parser, so every
rich-text render raised, with or without this PR; fixed on `main` together with this review. `main` alone: 3054 tests, 0 failures.
